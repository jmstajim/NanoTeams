import XCTest
@testable import NanoTeams

/// Behavioral tests for `SearchIndexCoordinator` — observable state and
/// lifecycle. Complements `SearchIndexServiceTests` (actor) and
/// `FileSystemWatcherTests` (FSEvents).
@MainActor
final class SearchIndexCoordinatorTests: XCTestCase {

    var tempDir: URL!
    var internalDir: URL!
    let fm = FileManager.default

    override func setUp() async throws {
        try await super.setUp()
        tempDir = fm.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .standardizedFileURL
        internalDir = tempDir.appendingPathComponent(".nanoteams/internal", isDirectory: true)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: internalDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempDir { try? fm.removeItem(at: tempDir) }
        tempDir = nil
        internalDir = nil
        try await super.tearDown()
    }

    private func write(_ relPath: String, content: String) throws {
        let url = tempDir.appendingPathComponent(relPath)
        try fm.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private func makeCoordinator() -> SearchIndexCoordinator {
        // Use a recording mock so the vector phase doesn't hit a real LM
        // Studio endpoint. Default `LMStudioEmbeddingClient()` would issue a
        // POST /v1/embeddings on every rebuild and pay either a connect
        // refused round-trip OR a real model response — adding ~2.5s/build.
        SearchIndexCoordinator(
            workFolderRoot: tempDir,
            internalDir: internalDir,
            embeddingClient: RecordingEmbedClient(),
            fileManager: fm,
            makeWatcher: FakeWatcherFactory.inert,
            watcherDebounce: 0.05
        )
    }

    // MARK: - Initial state

    // `async` is load-bearing: sync test methods on a `@MainActor` class that
    // construct a `@MainActor` type in the body trip the Xcode 26.3 protocol-
    // witness abort (see CLAUDE.md "Common API pitfalls when writing tests").
    // `makeCoordinator()` allocates `SearchIndexCoordinator`, which is
    // `@MainActor`-isolated.
    func testInitial_allCountersNil() async {
        let c = makeCoordinator()
        XCTAssertFalse(c.isBuilding)
        XCTAssertNil(c.tokenCount)
        XCTAssertNil(c.fileCount)
        XCTAssertNil(c.lastBuiltAt)
        XCTAssertNil(c.lastError)
    }

    // MARK: - start() populates counters

    func testStart_populatesObservableCounters() async throws {
        try write("A.swift", content: "class ScrollView {}")
        let c = makeCoordinator()
        await c.start()
        _ = await c.awaitIndex()
        XCTAssertNotNil(c.tokenCount)
        XCTAssertGreaterThan(c.tokenCount ?? 0, 0)
        XCTAssertEqual(c.fileCount, 1)
        XCTAssertNotNil(c.lastBuiltAt)
        XCTAssertFalse(c.isBuilding,
                       "After await, build must be complete → isBuilding == false")
        await c.stop()
    }

    // MARK: - stop() is safe before start()

    func testStop_beforeStart_isSafe() async {
        let c = makeCoordinator()
        await c.stop()
        XCTAssertFalse(c.isBuilding)
    }

    // MARK: - Double-start is safe

    func testDoubleStart_isSafe() async throws {
        try write("A.swift", content: "class Foo {}")
        let c = makeCoordinator()
        await c.start()
        await c.start()
        _ = await c.awaitIndex()
        XCTAssertEqual(c.fileCount, 1)
        await c.stop()
    }

    // MARK: - Rebuild after folder change

    func testRebuild_picksUpNewFile() async throws {
        try write("A.swift", content: "alpha")
        let c = makeCoordinator()
        await c.start()
        _ = await c.awaitIndex()
        XCTAssertEqual(c.fileCount, 1)

        try write("B.swift", content: "beta")
        await c.rebuild()
        _ = await c.awaitIndex()
        XCTAssertEqual(c.fileCount, 2)
        await c.stop()
    }

    // MARK: - Clear resets observable state

    func testClear_resetsAllCounters() async throws {
        try write("A.swift", content: "alpha")
        let c = makeCoordinator()
        await c.start()
        _ = await c.awaitIndex()
        XCTAssertEqual(c.fileCount, 1)

        await c.clear()
        XCTAssertNil(c.fileCount)
        XCTAssertNil(c.tokenCount)
        XCTAssertNil(c.lastBuiltAt)
        XCTAssertFalse(c.isBuilding)

        let indexFile = internalDir.appendingPathComponent("search_index.json")
        XCTAssertFalse(fm.fileExists(atPath: indexFile.path),
                       "clear() must delete the on-disk index")
    }

    // MARK: - awaitIndex when no build ran

    func testAwaitIndex_coldStart_triggersInitialBuild() async throws {
        try write("A.swift", content: "gamma")
        let c = makeCoordinator()
        // No start() — just await.
        let index = await c.awaitIndex()
        XCTAssertNotNil(index)
        XCTAssertEqual(index?.files.count, 1)
        await c.stop()
    }

    // MARK: - Signature-based fast path

    func testReopen_signatureMatches_reusesCacheWithoutRebuild() async throws {
        try write("A.swift", content: "alpha")
        let c = makeCoordinator()
        await c.start()
        let first = await c.awaitIndex()
        await c.stop()

        // Same folder, fresh coordinator — should reuse on-disk file.
        let c2 = makeCoordinator()
        await c2.start()
        let second = await c2.awaitIndex()
        XCTAssertEqual(first?.generatedAt, second?.generatedAt,
                       "Signature match → cache reused (same generatedAt).")
        await c2.stop()
    }

    func testReopen_folderMutated_rebuildsOnEnsureFresh() async throws {
        try write("A.swift", content: "alpha")
        let c = makeCoordinator()
        await c.start()
        _ = await c.awaitIndex()
        await c.stop()

        // Mutate the folder (add a file) so the signature differs.
        try write("B.swift", content: "beta")

        let c2 = makeCoordinator()
        await c2.start()
        let rebuilt = await c2.awaitIndex()
        XCTAssertEqual(rebuilt?.files.count, 2,
                       "Folder drift must trigger rebuild on start()/ensureFresh.")
        await c2.stop()
    }

    // MARK: - Regression: FS-watcher-path must not self-deadlock
    //
    // `scheduleEnsureFresh` sets `currentBuildTask` to the Task that will
    // invoke the build. A previous revision routed through `runBuild`, which
    // awaited `currentBuildTask.value` — the Task was awaiting itself, a
    // hard deadlock that would hang every indexing update after the first
    // folder change. Simulate the FS-watcher path via repeated rebuilds
    // and ensure each one actually completes within the timeout.

    func testRapidRebuilds_completeWithoutDeadlock() async throws {
        try write("A.swift", content: "alpha")
        let c = makeCoordinator()
        await c.start()
        _ = await c.awaitIndex()

        // Fire multiple rebuilds in quick succession. Each must complete;
        // if any self-awaits we'd time out the test.
        for _ in 0..<5 {
            await c.rebuild()
        }
        // After all builds finish, the counter observable must be populated.
        XCTAssertEqual(c.fileCount, 1)
        XCTAssertFalse(c.isBuilding)
        await c.stop()
    }

    func testConcurrentEnsureFresh_andAwaitIndex_doNotDeadlock() async throws {
        try write("A.swift", content: "alpha")
        let c = makeCoordinator()
        await c.start()

        // Dispatch concurrent ensureFresh + awaitIndex calls. If the
        // coalescing logic routed through `runBuild` on a self-referential
        // task handle, this would hang indefinitely.
        async let a: Void = c.ensureFresh()
        async let b: Void = c.ensureFresh()
        async let index = c.awaitIndex()
        _ = await (a, b)
        let built = await index
        XCTAssertEqual(built?.files.count, 1)
        await c.stop()
    }

    // MARK: - L1-L4: Vector-index lifecycle (mock-embed)

    /// Coordinator with a recording mock embedder — used by L/C_R tests that
    /// need to drive the vector-index path end-to-end without a live
    /// LM Studio.
    private func makeCoordinatorWithMockEmbedder(
        _ client: any EmbeddingClient,
        modelName: String = "test-model"
    ) -> SearchIndexCoordinator {
        SearchIndexCoordinator(
            workFolderRoot: tempDir,
            internalDir: internalDir,
            embeddingConfigProvider: {
                EmbeddingConfig(
                    baseURLString: "http://x",
                    modelName: modelName,
                    batchSize: 4,
                    requestTimeout: 5
                )
            },
            embeddingClient: client,
            fileManager: fm,
            makeWatcher: FakeWatcherFactory.inert,
            watcherDebounce: 0.05
        )
    }

    func testVectorLifecycle_enable_buildsVectorsToDisk() async throws {
        // L1: feature enabled + token index built → vector index also builds
        // and lands on disk (bin + meta).
        // Two files with overlapping tokens so each token appears in ≥ 2 files and survives
        // `SearchIndexPlanner.VocabularyFilter.default.minFileCount`.
        try write("A.swift", content: "class ScrollView { func makeScroll() {} }")
        try write("B.swift", content: "class ScrollView { func renderScroll() {} }")
        let client = RecordingEmbedClient()
        let c = makeCoordinatorWithMockEmbedder(client)
        await c.start()
        _ = await c.awaitIndex()

        // Vector index build runs inside the same performBuild — give it
        // a moment by polling `isBuildingVectorIndex`.
        await waitUntilVectorReady(c)

        // Bin + meta on disk.
        let bin = internalDir.appendingPathComponent("vocab_vectors.bin").path
        let meta = internalDir.appendingPathComponent("vocab_vectors.meta.json").path
        XCTAssertTrue(fm.fileExists(atPath: bin))
        XCTAssertTrue(fm.fileExists(atPath: meta))

        // State = .ready with non-zero count.
        guard case .ready(_, _, let count) = c.vectorIndexState else {
            XCTFail("Expected .ready, got \(c.vectorIndexState)"); return
        }
        XCTAssertGreaterThan(count, 0,
                             "Building on a non-empty corpus must produce vectors")
        XCTAssertGreaterThan(client.callCount, 0)
        await c.stop()
    }

    func testVectorLifecycle_clear_removesVectorFilesFromDisk() async throws {
        // L2: `clear()` removes BOTH token and vector files. This is what
        // `onExploratorySearchSettingChanged(false)` ultimately does.
        try write("A.swift", content: "class ScrollView {}")
        try write("B.swift", content: "class ScrollView {}")
        let c = makeCoordinatorWithMockEmbedder(RecordingEmbedClient())
        await c.start()
        await waitUntilVectorReady(c)

        let bin = internalDir.appendingPathComponent("vocab_vectors.bin").path
        let meta = internalDir.appendingPathComponent("vocab_vectors.meta.json").path
        XCTAssertTrue(fm.fileExists(atPath: bin))

        await c.clear()

        XCTAssertFalse(fm.fileExists(atPath: bin),
                       "clear() must delete vocab_vectors.bin")
        XCTAssertFalse(fm.fileExists(atPath: meta),
                       "clear() must delete vocab_vectors.meta.json")
        XCTAssertEqual(c.vectorIndexState, .missing)
    }

    func testVectorLifecycle_rebuildAfterClear_isFullBuild() async throws {
        // L3: off → on cycle rebuilds from scratch. After clear, a fresh
        // coordinator must embed the vocab again.
        try write("A.swift", content: "class ScrollView {}")
        try write("B.swift", content: "class ScrollView {}")
        let client1 = RecordingEmbedClient()
        let c1 = makeCoordinatorWithMockEmbedder(client1)
        await c1.start()
        await waitUntilVectorReady(c1)
        let firstBuildCalls = client1.callCount
        XCTAssertGreaterThan(firstBuildCalls, 0)
        await c1.clear()

        // Fresh coordinator (simulates off → on toggle).
        let client2 = RecordingEmbedClient()
        let c2 = makeCoordinatorWithMockEmbedder(client2)
        await c2.start()
        await waitUntilVectorReady(c2)

        XCTAssertGreaterThan(client2.callCount, 0,
                             "Fresh coordinator post-clear must re-embed from scratch")
        await c2.stop()
    }

    func testVectorLifecycle_reopen_reusesDiskIndex() async throws {
        // L4: coordinator stops (folder close) but bin+meta stay. Second
        // coordinator reads them via load() — no new embed calls.
        try write("A.swift", content: "class ScrollView {}")
        try write("B.swift", content: "class ScrollView {}")
        let client1 = RecordingEmbedClient()
        let c1 = makeCoordinatorWithMockEmbedder(client1)
        await c1.start()
        await waitUntilVectorReady(c1)
        let firstBuildCalls = client1.callCount
        await c1.stop()

        // Second coordinator — same tempDir, same internalDir, files still
        // on disk. `start()` calls `vectorIndex.load()` first, then
        // `ensureFresh` → diff finds empty delta → zero embed calls.
        let client2 = RecordingEmbedClient()
        let c2 = makeCoordinatorWithMockEmbedder(client2)
        await c2.start()

        // NOT `waitUntilVectorReady` here, and the difference is the whole test. `start()`
        // seeds `.ready` from DISK before it schedules anything, so that wait returns on its
        // first iteration — and the negative assertion below then runs BEFORE the window in
        // which a re-embed could occur has opened, let alone closed. A regression that does
        // re-embed issues its batch several suspensions later and passes unnoticed
        // (DEBTS.md D-30).
        //
        // "Nothing must have happened" needs the window CLOSED, which takes two steps: a real
        // join on the token pipeline (not a sleep), then a bounded drain until both task slots
        // are empty. Only then is zero a fact rather than a coincidence of timing.
        _ = await c2.awaitIndex()
        for _ in 0..<200 {
            if c2._testCurrentTokenBuildTaskIsNil, c2._testCurrentVectorBuildTaskIsNil { break }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(client2.callCount, 0,
                       "Reopening a folder with on-disk vectors must not re-embed")
        guard case .ready(_, _, let count) = c2.vectorIndexState else {
            XCTFail("Expected .ready from disk, got \(c2.vectorIndexState)"); return
        }
        XCTAssertGreaterThan(count, 0)
        await c2.stop()
        _ = firstBuildCalls
    }

    // MARK: - C_R1-C_R3: Vector-index concurrency

    func testRebuildVectorIndex_concurrent_serializesThroughTask() async throws {
        // C_R1: two concurrent rebuildVectorIndex() calls must serialize.
        // After the first build the vocab is covered — the second call sees
        // an empty diff (no new tokens) and makes ZERO embed calls.
        try write("A.swift", content: "class ScrollView {}")
        try write("B.swift", content: "class ScrollView {}")
        let client = RecordingEmbedClient()
        let c = makeCoordinatorWithMockEmbedder(client)
        await c.start()
        await waitUntilVectorReady(c)
        let warmCalls = client.callCount

        async let a: Void = c.rebuildVectorIndex()
        async let b: Void = c.rebuildVectorIndex()
        _ = await (a, b)

        // Serialized: both awaited the same underlying task's result via
        // `currentVectorBuildTask`. Second call saw empty diff.
        XCTAssertEqual(client.callCount, warmCalls,
                       "Concurrent rebuilds must not double-embed — serializer + smart-diff")
        XCTAssertFalse(c.isBuildingVectorIndex,
                       "Both builds must have finished cleanly")
        await c.stop()
    }

    /// `rebuildVectorIndexFull` is the overflow-menu "re-embed everything" action, and the
    /// ONLY thing separating it from the button next to it is `force: true`. Its whole reason
    /// to exist is the case the smart diff cannot see — the vocabulary is unchanged but the
    /// EMBEDDINGS are stale (the user switched embedding models, or suspects drift). A
    /// forgotten `force` makes it a silent no-op that looks like it worked.
    ///
    /// RED: change `runVectorBuild(force: true)` to `force: false` → the second build makes
    /// zero embed calls and this fails, while the sibling test above still passes.
    func testRebuildVectorIndexFull_reEmbedsEvenWhenTheVocabIsUnchanged() async throws {
        try write("A.swift", content: "class ScrollView {}")
        let client = RecordingEmbedClient()
        let c = makeCoordinatorWithMockEmbedder(client)
        await c.start()
        await waitUntilVectorReady(c)
        let warmCalls = client.callCount
        XCTAssertGreaterThan(warmCalls, 0, "premise: the first build must have embedded something")

        // Premise: the smart-diff path is a genuine no-op here, so any embedding the FULL
        // rebuild does is attributable to `force` and not to a changed vocabulary.
        await c.rebuildVectorIndex()
        XCTAssertEqual(client.callCount, warmCalls,
                       "premise: an unchanged vocab must make the incremental rebuild a no-op")

        await c.rebuildVectorIndexFull()

        XCTAssertGreaterThan(client.callCount, warmCalls,
                             "a full rebuild must discard the existing embeddings and re-embed")
        guard case .ready = c.vectorIndexState else {
            return XCTFail("a full rebuild must end ready, got \(c.vectorIndexState)")
        }
        XCTAssertFalse(c.isBuildingVectorIndex)
        await c.stop()
    }

    func testStop_duringVectorBuild_awaitsInFlightTask() async throws {
        // C_R3: stop() cancels the in-flight vector task and awaits its
        // exit. After stop() returns, `isBuildingVectorIndex` must be false
        // and no additional progress events fire.
        try write("A.swift", content: "alpha beta gamma delta epsilon")
        try write("B.swift", content: "alpha zeta eta theta iota")
        let client = SlowRecordingEmbedClient()
        client.delayNanos = 100_000_000  // 100ms per batch
        let c = makeCoordinatorWithMockEmbedder(client)

        let startTask = Task { await c.start() }
        // Wait until vector-build is underway, then stop.
        try await Task.sleep(for: .milliseconds(50))
        await c.stop()
        await startTask.value

        XCTAssertFalse(c.isBuildingVectorIndex,
                       "stop() must leave isBuildingVectorIndex=false")
    }

    // MARK: - Regression: start() must return promptly (non-blocking on build)

    /// User bug: "выключение не останавливает индексацию". If `start()`
    /// awaited the initial `ensureFresh()` through to completion, the
    /// orchestrator's serial toggle chain would queue OFF behind a multi-
    /// minute embedding pass. `start()` must now schedule the build as a
    /// detached Task and return in milliseconds so toggle OFF can reach
    /// `stop()` and cancel the in-flight build.
    func testStart_returnsBeforeVectorBuildCompletes() async throws {
        try write("A.swift", content: "class ScrollView { func makeScrollView() {} }")
        try write("B.swift", content: "class ScrollView { func renderScroll() {} }")
        let client = SlowRecordingEmbedClient()
        client.delayNanos = 300_000_000  // 300ms per batch — long enough to dominate start()

        let c = makeCoordinatorWithMockEmbedder(client)

        let started = Date()
        await c.start()
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertLessThan(elapsed, 0.25,
                          "start() must return before the first embed batch finishes (\(elapsed)s).")
        // Build might not even have reached the vector phase yet — that's the
        // whole point. Drain by cancelling to release the slow client.
        await c.stop()
    }

    /// Companion regression: after `start()` returns, the build is still in
    /// flight and `isBuilding` / `isBuildingVectorIndex` eventually flip on.
    /// Without this guarantee the UI would never see "indexing in progress"
    /// because start() returned before the build even started.
    func testStart_returnsQuickly_butBuildStillRunsInBackground() async throws {
        try write("A.swift", content: "class ScrollView { func makeScrollView() {} }")
        try write("B.swift", content: "class ScrollView { func renderScroll() {} }")
        let client = SlowRecordingEmbedClient()
        client.delayNanos = 100_000_000

        let c = makeCoordinatorWithMockEmbedder(client)
        await c.start()

        // Poll up to 1s for the build to actually have started (either token
        // flag or vector flag should flip true at some point).
        var observedBuilding = false
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            if c.isBuilding || c.isBuildingVectorIndex {
                observedBuilding = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(observedBuilding,
                      "Background build must be observable via isBuilding/isBuildingVectorIndex after start() returns.")

        await c.stop()
    }

    /// User bug: toggle OFF mid-build must cancel the build and settle all
    /// observable flags off within a reasonable window — users click OFF
    /// and expect indexing to stop immediately, not finish first.
    func testStop_duringBuild_settlesFlagsOffPromptly() async throws {
        try write("A.swift", content: "alpha beta gamma delta")
        try write("B.swift", content: "alpha epsilon zeta eta")
        let client = SlowRecordingEmbedClient()
        client.delayNanos = 200_000_000
        let c = makeCoordinatorWithMockEmbedder(client)

        await c.start()
        // Let the build actually enter its embed loop.
        try await Task.sleep(for: .milliseconds(80))

        let stopStart = Date()
        await c.stop()
        let stopElapsed = Date().timeIntervalSince(stopStart)

        XCTAssertLessThan(stopElapsed, 1.0,
                          "stop() must interrupt the build — not wait for all embed batches (\(stopElapsed)s).")
        XCTAssertFalse(c.isBuilding,
                       "Token-build flag must be off after stop().")
        XCTAssertFalse(c.isBuildingVectorIndex,
                       "Vector-build flag must be off after stop().")
    }

    /// Regression: deterministic companion to `testStop_duringBuild_*`. The
    /// coordinator's `pendingVectorRefresh` flag is intentionally set BEFORE
    /// `stop()` to simulate an FS-event-driven refresh arriving mid-build.
    /// Pre-fix, V1's tail (`if pendingVectorRefresh { startVectorBuild() }`)
    /// would replace `currentVectorBuildTask` with a fresh, uncancelled V2
    /// after V1 was cancelled, and `stop()`'s second `await` would run V2
    /// to completion. The fix gates respawns behind `isStopped` and drains
    /// any in-flight successor in a loop. This test proves no embed batches
    /// run after `stop()` returns — strictly observable, not wall-clock.
    func testStop_disarmsPendingRespawn() async throws {
        try write("A.swift", content: "alpha beta gamma delta epsilon zeta eta")
        try write("B.swift", content: "alpha beta gamma delta epsilon zeta eta")
        let client = SlowRecordingEmbedClient()
        client.delayNanos = 200_000_000
        let c = makeCoordinatorWithMockEmbedder(client)

        await c.start()
        // Let the build actually enter its embed loop.
        try await Task.sleep(for: .milliseconds(80))

        // Force the respawn arm without depending on FSEvents timing.
        c._testForcePendingVectorRefresh()
        await c.stop()

        // Drain-loop post-condition: the vector slot is nil after stop().
        XCTAssertTrue(c._testCurrentVectorBuildTaskIsNil,
                      "stop() must drain the vector slot to nil.")
        XCTAssertFalse(c.isBuildingVectorIndex,
                       "Vector-build flag must be off after stop() drains all successors.")

        // After stop() returns, no further embed batches must run — even
        // if a successor build was queued via pendingVectorRefresh. Snapshot
        // call count AFTER both the in-flight cancellation and any drain
        // have settled (above assertion proves they have), then verify the
        // count is stable across a window long enough for a full successor
        // build (2 batches × 200ms = 400ms) to surface had it been spawned.
        let callsAfterStop = client.callCount
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(client.callCount, callsAfterStop,
                       "stop() must disarm pendingVectorRefresh — no successor build allowed.")
    }

    /// Regression: a late FS-event-driven refresh that reaches the
    /// coordinator AFTER `stop()` returned must not install a vector task.
    /// Production scenario: the watcher's `onChange` callback creates a
    /// `Task { @MainActor in scheduleEnsureFresh() }` BEFORE `stop()` tears
    /// the watcher down. That Task is queued on MainActor and runs even
    /// after the watcher is gone. Without `startVectorBuild`'s `isStopped`
    /// gate, the late refresh would spawn a fresh vector build that
    /// outlives the user's "stop" intent. We simulate the post-stop call
    /// directly via `_testRequestVectorRefresh` rather than racing the
    /// real watcher.
    func testStop_blocksLateRefreshRequest() async throws {
        try write("A.swift", content: "alpha beta gamma delta")
        let client = RecordingEmbedClient()
        let c = makeCoordinatorWithMockEmbedder(client)

        await c.start()
        await waitUntilVectorReady(c)
        await c.stop()
        let callsAfterStop = client.callCount

        // Simulate a late watcher-driven refresh request landing on MainActor
        // after stop() returned. Pre-fix this would spawn a fresh build via
        // startVectorBuild; post-fix the isStopped gate must reject it.
        c._testRequestVectorRefresh()

        // No task should have been installed in the slot…
        XCTAssertTrue(c._testCurrentVectorBuildTaskIsNil,
                      "Late refresh request post-stop must not install a vector task.")

        // …and no embed batches should run when given time to surface.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(client.callCount, callsAfterStop,
                       "Gate must block the embed pipeline from running post-stop.")
        XCTAssertFalse(c.isBuildingVectorIndex,
                       "Vector-build flag must stay off after a late blocked refresh.")
    }

    /// Regression: `stop()` sets `isStopped = true`; `start()` must clear it.
    /// Without the reset, the coordinator is permanently disarmed for
    /// FS-event-driven respawns after the first stop/start cycle —
    /// `startVectorBuild`'s gate refuses every subsequent invocation.
    ///
    /// ## This test was VACUOUS until 2026-08-29, and its own RED marker proved it
    ///
    /// It used to wait for `.ready` after the restart and assert `count > 0`. Neither observes
    /// the reset. `stop()` does not clear `vectorIndexState` (see its body — it clears the
    /// watcher, the flags and the tasks, never the state), and `start()` re-seeds the state from
    /// DISK via `await vectorIndex.load()` BEFORE it calls `scheduleEnsureFresh()`. So the second
    /// wait returned on its first iteration, without a single suspension, against the index the
    /// FIRST lifecycle had already built — and `count > 0` was answered by that same old index.
    ///
    /// The proof is the marker this docstring used to carry: removing `isStopped = false` from
    /// `start()` left the test GREEN, because `load()` is not gated by that flag. A RED marker
    /// that does not go red is worse than none — it certifies coverage that does not exist
    /// (DEBTS.md D-30).
    ///
    /// What discriminates is a NEW embed batch: B.swift's tokens can only reach the index if
    /// `startVectorBuild` was allowed to run, which is exactly what the flag gates.
    ///
    /// RED: drop `isStopped = false` from `SearchIndexCoordinator.start()` → the restarted
    /// coordinator's build is gated to a no-op, no batch is issued, and the wait below fails
    /// naming what it waited for. Verified 2026-08-29: red with the mutation, green without.
    func testStartAfterStop_reArmsCoordinator() async throws {
        try write("A.swift", content: "alpha beta gamma delta")
        let client = RecordingEmbedClient()
        let c = makeCoordinatorWithMockEmbedder(client)

        // First lifecycle: start -> stop. After this, isStopped is true.
        await c.start()
        await waitUntilVectorReady(c)
        await c.stop()
        let callsAfterStop = client.callCount

        // Second lifecycle: start again. If isStopped weren't cleared, the
        // vector build would never complete because every `startVectorBuild`
        // call would be gated to no-op.
        try write("B.swift", content: "epsilon zeta eta theta")
        await c.start()

        // NOT `waitUntilVectorReady`: `start()` seeds `.ready` from disk before scheduling
        // anything, so that wait is answered by the previous lifecycle and observes nothing.
        await waitUntil("the restarted coordinator to embed B.swift's new tokens") {
            client.callCount > callsAfterStop
        }
        // Two separate claims, so two waits. The batch above proves the rebuild was ALLOWED to
        // run (the thing `isStopped = false` gates); `.ready` proves it FINISHED. Collapsing
        // them loses the first, and asserting `.ready` right after the batch fails on
        // `building(processed: 4, total: 4)` — measured, not predicted.
        await waitUntil("the rebuild to settle to .ready") {
            if case .ready = c.vectorIndexState { return true }
            return false
        }

        guard case .ready(_, _, let count) = c.vectorIndexState else {
            XCTFail("Expected .ready after restart, got \(c.vectorIndexState)")
            return
        }
        XCTAssertGreaterThan(count, 0,
                             "Coordinator must rebuild after stop+start; isStopped must be cleared by start().")
        await c.stop()
    }

    /// Helper: poll `vectorIndexState` until `.ready` or timeout. Used by
    /// lifecycle tests where the build completes asynchronously inside
    /// `start()`. Default 10s — generous for parallel CI runners; the loop
    /// returns the moment state flips to `.ready`, so a healthy build pays
    /// no extra time.
    private func waitUntilVectorReady(
        _ c: SearchIndexCoordinator, timeoutSeconds: Double = 10.0,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        await waitUntil(
            "vectorIndexState == .ready", timeoutSeconds: timeoutSeconds, file: file, line: line
        ) {
            if case .ready = c.vectorIndexState { return true }
            return false
        }
        if case .ready = c.vectorIndexState { return }
        XCTFail("vectorIndexState did not reach .ready within \(timeoutSeconds)s", file: file, line: line)
    }

    // MARK: - Closing the folder writes the index

    /// The closing half of the lifecycle. A build leaves its result in memory and marks it
    /// unsaved; `stop()` is where it lands on disk — which is what makes the NEXT open cheap.
    ///
    /// RED: drop the `flush` call from `stop()` → the file keeps the full rebuild's stamp, and
    /// every increment of the session is lost on close.
    func testStop_writesTheOutstandingIncrement() async throws {
        try write("A.swift", content: "let alpha = 1")
        let c = makeCoordinator()
        await c.start()
        _ = await c.awaitIndex()
        let indexFile = internalDir.appendingPathComponent("search_index.json")
        let afterBuild = try XCTUnwrap(
            fm.attributesOfItem(atPath: indexFile.path)[.modificationDate] as? Date)

        try await Task.sleep(for: .milliseconds(20))
        try write("B.swift", content: "let beta = 2")
        let incremental = await c.awaitIndex()
        XCTAssertEqual(incremental?.files.count, 2, "arrange: the increment ran")
        XCTAssertEqual(
            try XCTUnwrap(fm.attributesOfItem(atPath: indexFile.path)[.modificationDate] as? Date),
            afterBuild, "an increment must stay in memory")

        await c.stop()
        XCTAssertGreaterThan(
            try XCTUnwrap(fm.attributesOfItem(atPath: indexFile.path)[.modificationDate] as? Date),
            afterBuild, "closing the folder is what writes it")
    }

    /// Closing a folder nobody edited must not rewrite a megabyte.
    func testStop_withNothingOutstanding_doesNotRewrite() async throws {
        try write("A.swift", content: "let alpha = 1")
        let c = makeCoordinator()
        await c.start()
        _ = await c.awaitIndex()
        let indexFile = internalDir.appendingPathComponent("search_index.json")
        let afterBuild = try XCTUnwrap(
            fm.attributesOfItem(atPath: indexFile.path)[.modificationDate] as? Date)

        try await Task.sleep(for: .milliseconds(20))
        await c.stop()
        XCTAssertEqual(
            try XCTUnwrap(fm.attributesOfItem(atPath: indexFile.path)[.modificationDate] as? Date),
            afterBuild)
    }

    /// `clear()` must not write the index it is about to delete.
    ///
    /// RED: call `stop()` instead of `stop(flush: false)` in `clear()` → the file is rewritten
    /// microseconds before `removeItem`, which is pure cost and, on a locked directory, reports
    /// a persist failure as though the CLEAR had failed.
    func testClear_doesNotWriteBeforeDeleting() async throws {
        try write("A.swift", content: "let alpha = 1")
        let c = makeCoordinator()
        await c.start()
        _ = await c.awaitIndex()
        try write("B.swift", content: "let beta = 2")
        _ = await c.awaitIndex()

        await c.clear()
        let indexFile = internalDir.appendingPathComponent("search_index.json")
        XCTAssertFalse(fm.fileExists(atPath: indexFile.path))
        XCTAssertNil(c.lastError, "a clean clear reports nothing")
    }

    /// A failed closing write is the LAST moment a human can learn about it — there is no next
    /// build to report it, because the folder is closing.
    ///
    /// RED: drop the `lastPersistError` read from `stop(flush:)` → the index silently fails to
    /// save and the next launch quietly pays a full rebuild.
    func testStop_persistFailure_reachesLastError() async throws {
        try write("A.swift", content: "let alpha = 1")
        let c = makeCoordinator()
        await c.start()
        _ = await c.awaitIndex()

        try write("B.swift", content: "let beta = 2")
        _ = await c.awaitIndex()

        chmod(internalDir.path, 0o500)
        defer { chmod(internalDir.path, 0o700) }
        try XCTSkipIf(
            (try? Data("probe".utf8).write(to: internalDir.appendingPathComponent("w.tmp"))) != nil,
            "this user can write to a 0o500 directory (root?)")

        await c.stop()
        XCTAssertTrue(c.saveFailure?.contains("Failed to save search index") == true,
                      "got: \(c.saveFailure ?? "nil")")
        XCTAssertNil(c.lastError,
                     "and NOT through the card's aggregate, which nothing renders after a stop: "
                         + "\(c.lastError ?? "nil")")
    }

    /// …and a folder whose only trouble is a walk WARNING closes in silence.
    ///
    /// `buildError` is the aggregate diagnostic about the index — a persist failure, a corrupt
    /// load, or "Index built with N warning(s). Some files may be missing from the index." The
    /// last of those is a standing fact about the folder, true all session and already on the
    /// Advanced card; raising it at teardown, out of a slot named for a save, says a write
    /// failed when none did.
    ///
    /// RED: have `stop(flush:)` write the failure into `buildError` and let
    /// `tearDownSearchIndexCoordinator` read the `lastError` aggregate → closing any folder that
    /// holds one outward symlink pops "Some files may be missing from the index" as a save
    /// failure.
    func testStop_withOnlyWalkWarnings_reportsNoSaveFailure() async throws {
        try write("A.swift", content: "let alpha = 1")
        let outside = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: outside) }
        try fm.createSymbolicLink(at: tempDir.appendingPathComponent("escape"),
                                  withDestinationURL: outside)

        let c = makeCoordinator()
        await c.start()
        _ = await c.awaitIndex()
        XCTAssertTrue(c.buildError?.contains("warning") == true,
                      "anti-vacuum — the fixture must actually warn: \(c.buildError ?? "nil")")

        await c.stop()

        XCTAssertNil(c.saveFailure, "nothing failed to save: \(c.saveFailure ?? "nil")")
    }

    /// `tokenCount` is the settings card's "words" number, and it now counts the vocabulary
    /// rather than a `tokens[]` array that no longer exists.
    func testTokenCount_reportsTheVocabularySize() async throws {
        try write("A.swift", content: "let alphaword = 1")
        let c = makeCoordinator()
        await c.start()
        let index = await c.awaitIndex()
        XCTAssertEqual(c.tokenCount, index?.vocabulary.count)
        XCTAssertGreaterThan(c.tokenCount ?? 0, 0, "anti-vacuum")
    }

}

// MARK: - File-private mock embed clients

/// Deterministic embedding client that records calls. Returns one 3-dim
/// vector per input, encoding the call index so tests can tell calls apart.
private final class RecordingEmbedClient: EmbeddingClient, @unchecked Sendable {
    private let lock = NSLock()
    var callCount = 0

    func embed(texts: [String], config: EmbeddingConfig) async throws -> [[Float]] {
        let index: Int = lock.withLock {
            let index = callCount
            callCount += 1
            return index
        }
        return texts.enumerated().map { (i, _) in
            [Float(index) + Float(i) * 0.01, 0, 0]
        }
    }
}

/// Variant that sleeps before returning so a concurrent `stop()` /
/// `Task.cancel()` has time to fire.
private final class SlowRecordingEmbedClient: EmbeddingClient, @unchecked Sendable {
    private let lock = NSLock()
    var callCount = 0
    var delayNanos: UInt64 = 0

    func embed(texts: [String], config: EmbeddingConfig) async throws -> [[Float]] {
        let delay: UInt64 = lock.withLock {
            callCount += 1
            return delayNanos
        }
        if delay > 0 { try await Task.sleep(for: .nanoseconds(delay)) }
        try Task.checkCancellation()
        return texts.map { _ in [1, 0, 0] }
    }
}
