import Foundation

/// Append-only history of benchmark runs, in two JSONL files — and two more beside them for the
/// runs on providers NanoTeams 2.0.0 does not know (`newerProviderRunsURL`, DEBTS Q-20).
///
/// **Why JSONL.** The shape `NetworkLogger` carried until 2026-08-21 decoded the whole array,
/// appended, and re-encoded it on every write — O(n²) — and its `try? decode ?? []` silently
/// truncated the entire file when one byte went wrong. Fatal for a history that must accumulate
/// for months: here one corrupt line costs one row. (That logger has since been converted too —
/// all three now append through `JSONLFileLog`, the single home of the `seekToEnd` body this
/// store originally copied from `ToolCallLogger`.)
///
/// **Why two files.** `results.jsonl` is a row per sample; `provenance.jsonl` is a row per run.
/// Provenance is what makes a row from six months ago interpretable, and repeating it on every
/// sample would multiply the file for no new fact. Same split as
/// `benchmark_prompt_processing.sh`, and the same on-disk format — so its output and this app's
/// are mutually readable.
///
/// **Why Application Support and not the work folder.** Generation speed is a fact about the
/// machine and the model; it has nothing to do with which folder is open, and it must survive
/// switching folders.
nonisolated final class BenchmarkHistoryStore: @unchecked Sendable {

    /// `~/Library/Application Support/NanoTeams/benchmarks/`.
    ///
    /// Deliberately BESIDE `.nanoteams/`, not inside it: `~/Library/Application Support/NanoTeams/`
    /// is itself the default WORK FOLDER (`NTMSOrchestrator.defaultStorageURL`) and carries a full
    /// `.nanoteams/internal/` tree. Filing benchmark history under that tree would tie a
    /// machine-scoped fact to one work folder — the exact coupling this store exists to avoid.
    /// The directory itself comes from `NTMSPaths.MachineStore`, the table the bash sandbox's
    /// deny list reads too (F6 S9, 2026-11-12).
    static var defaultDirectory: URL { NTMSPaths.machineStorageURL(.benchmarks) }

    let directory: URL
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let queue = DispatchQueue(label: "com.nanoteams.benchmarkhistory")

    var samplesURL: URL { directory.appendingPathComponent("results.jsonl", isDirectory: false) }
    var runsURL: URL { directory.appendingPathComponent("provenance.jsonl", isDirectory: false) }

    /// Where a run on a provider NanoTeams 2.0.0 does not know is recorded, with its samples —
    /// two files 2.0.0 never opens (`OlderReleaseProviders`, DEBTS Q-20). 2.0.0 prunes its own
    /// files after every measurement and keeps only the runs it can decode, so a Splash run in
    /// `provenance.jsonl` lost itself and every sample on the first measurement there.
    var newerProviderSamplesURL: URL {
        directory.appendingPathComponent("results.newer-providers.jsonl", isDirectory: false)
    }
    var newerProviderRunsURL: URL {
        directory.appendingPathComponent("provenance.newer-providers.jsonl", isDirectory: false)
    }

    /// One place of the history: a runs file and its samples file. Every run and its samples are
    /// in the same place.
    private struct Place {
        let runs: URL
        let samples: URL
    }

    private var sharedPlace: Place { Place(runs: runsURL, samples: samplesURL) }
    private var newerProviderPlace: Place { Place(runs: newerProviderRunsURL, samples: newerProviderSamplesURL) }
    private var places: [Place] { [sharedPlace, newerProviderPlace] }

    init(directory: URL = BenchmarkHistoryStore.defaultDirectory, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
        self.encoder = JSONCoderFactory.makeJSONLEncoder()
        self.decoder = JSONCoderFactory.makeDateDecoder()
    }

    // MARK: - Append

    /// Records `run` in the place its provider decides: 2.0.0's files for a provider 2.0.0
    /// decodes, the newer-provider files otherwise.
    func append(run: GenerationBenchmarkRun) {
        let place = OlderReleaseProviders.decodes(providerRawValue: run.provider.rawValue)
            ? sharedPlace : newerProviderPlace
        queue.sync { appendLine(for: run, to: place.runs) }
    }

    /// Records samples beside their run: a sample whose run is in the newer-provider file goes
    /// there; any other — its run in 2.0.0's file, or not recorded at all — goes to 2.0.0's.
    func append(samples: [GenerationBenchmarkSample]) {
        guard !samples.isEmpty else { return }
        queue.sync {
            let newerProviderRuns: Set<UUID> = runIDs(at: newerProviderRunsURL)
            for sample in samples {
                let place = newerProviderRuns.contains(sample.runID) ? newerProviderPlace : sharedPlace
                appendLine(for: sample, to: place.samples)
            }
        }
    }

    // MARK: - Load

    /// Rows from both places, oldest first. A line that fails to decode is skipped and costs only
    /// itself — never the file.
    func loadRuns() -> [GenerationBenchmarkRun] {
        queue.sync {
            places.flatMap { decodeLines(at: $0.runs) as [GenerationBenchmarkRun] }
                .enumerated()
                .sorted { ($0.element.startedAt, $0.offset) < ($1.element.startedAt, $1.offset) }
                .map(\.element)
        }
    }

    func loadSamples() -> [GenerationBenchmarkSample] {
        queue.sync { places.flatMap { decodeLines(at: $0.samples) as [GenerationBenchmarkSample] } }
    }

    // MARK: - Prune

    /// Evicts the oldest runs this build can read beyond `limit` — ranked across both places —
    /// and the samples belonging to THEM, and nothing else.
    ///
    /// Filters LINES, exactly as `delete` does: a line this build cannot decode — a run a newer
    /// build recorded against a provider this one does not know, a line torn by a crash — stays
    /// where it is, byte for byte, and is not counted against the limit (it cannot be dated, so it
    /// cannot be ranked). The samples pass removes the evicted runs' samples rather than keeping
    /// only the survivors', because a run this build cannot read still owns samples it CAN read:
    /// keeping the survivors' would delete a newer build's measurements on the first prune here
    /// (until 2026-11-30 this decoded both files, kept the newest rows and re-encoded them).
    ///
    /// Rewrites through a temp file plus `replaceItemAt`, NOT through the append handle: a
    /// truncate-and-rewrite in place leaves the history empty if the process dies mid-write, and
    /// the whole point of these files is that they survive. Each place's runs file is rewritten
    /// first, and its samples pass is skipped if that failed — the same torn-state order as
    /// `delete`.
    func prune(limit: Int = BenchmarkMetricsPolicy.historyRowLimit) {
        queue.sync {
            let runs = places.flatMap { decodeLines(at: $0.runs) as [GenerationBenchmarkRun] }
            guard runs.count > limit else { return }
            let evicted = Set(
                runs.sorted { $0.startedAt < $1.startedAt }.dropLast(max(limit, 0)).map(\.id))
            for place in places {
                let pass = removeLines(at: place.runs) { (run: GenerationBenchmarkRun) in
                    evicted.contains(run.id)
                }
                guard pass.failure == nil else { continue }
                _ = removeLines(at: place.samples) { (sample: GenerationBenchmarkSample) in
                    evicted.contains(sample.runID)
                }
            }
        }
    }

    // MARK: - Delete

    /// What a delete did, in the only four shapes a caller renders differently.
    ///
    /// Not `Void`. Appending is best-effort by design — a measurement must never fail because its
    /// record could not be written — but a DELETE is the user's own instruction, confirmed against
    /// a sentence promising a count. A write that failed silently there leaves the rows on screen
    /// and the user clicking again forever.
    nonisolated enum DeleteOutcome: Equatable, Sendable {
        /// Everything asked for is gone. Also the answer when nothing matched: both leave the
        /// history in the state the caller asked for.
        case removed
        /// No runs file could be rewritten, so nothing was — no samples pass ran.
        case nothingWritten(reason: String)
        /// Some of the runs are gone and some are not: the runs are in two places (`places`),
        /// and the second could not be rewritten after the first was.
        case runsLeftBehind(reason: String)
        /// The runs are gone; `rows` sample lines are not. Still CONSISTENT rather than corrupt:
        /// every reader joins from runs to samples, so those rows are invisible, not wrong.
        case samplesLeftBehind(rows: Int, reason: String)
    }

    /// Removes the named runs and every sample belonging to them, from both places.
    ///
    /// Every file is rewritten inside ONE queue hop, so no reader can catch the history
    /// half-deleted — a run whose samples are already gone would summarise as a failure and read
    /// as a measurement that went wrong rather than as one the user removed.
    ///
    /// Filters LINES rather than decoded rows, as `prune` does: a line this build cannot decode
    /// is a line it cannot identify either, so it is kept. Deleting one model's runs must not
    /// silently purge a corrupt neighbour — the whole reason these files are JSONL is that one bad
    /// line costs one row.
    ///
    /// A file nothing matched is not rewritten at all, so an unrelated delete never touches its
    /// mtime and never risks its contents.
    /// Runs are rewritten FIRST, and a place's samples pass does not run if its runs pass failed.
    /// The order decides which torn state a failure can leave, and only one of the two is
    /// survivable: every reader joins runs → samples, so a sample whose run is gone is invisible,
    /// while a run whose samples are gone still renders — as a measurement that produced nothing,
    /// which is a lie about a run the user asked to remove.
    @discardableResult
    func delete(runIDs: Set<UUID>) -> DeleteOutcome {
        guard !runIDs.isEmpty else { return .removed }
        return queue.sync {
            var runsWritten = false
            var runsFailure: String?
            var samplesLeft = 0
            var samplesFailure: String?
            for place in places {
                let runs = removeLines(at: place.runs) { (run: GenerationBenchmarkRun) in
                    runIDs.contains(run.id)
                }
                if let reason = runs.failure {
                    runsFailure = runsFailure ?? reason
                    continue
                }
                runsWritten = runsWritten || runs.matched > 0
                let samples = removeLines(at: place.samples) { (sample: GenerationBenchmarkSample) in
                    runIDs.contains(sample.runID)
                }
                if let reason = samples.failure {
                    samplesLeft += samples.matched
                    samplesFailure = samplesFailure ?? reason
                }
            }
            return Self.outcome(
                runsWritten: runsWritten, runsFailure: runsFailure,
                samplesLeft: samplesLeft, samplesFailure: samplesFailure)
        }
    }

    /// Removes the entire history — every file of both places, corrupt lines and all.
    ///
    /// Deletes rather than truncates: an absent file is the state a fresh install is in, and it is
    /// the one state every path here already handles (`loadRuns` returns `[]`, `append` recreates).
    /// Leaving empty files behind would invent a state nothing else in this type knows.
    /// The directory stays: it carries owner-only permissions this app set, and re-creating it is
    /// the one part of the layout that can fail.
    @discardableResult
    func clear() -> DeleteOutcome {
        queue.sync {
            // Same order and the same reason as `delete`: runs first, so a failure between the two
            // leaves samples nothing joins to rather than runs that render as empty measurements.
            var runsWritten = false
            var runsFailure: String?
            var samplesLeft = 0
            var samplesFailure: String?
            for place in places {
                do {
                    if fileManager.fileExists(atPath: place.runs.path) {
                        try fileManager.removeItem(at: place.runs)
                        runsWritten = true
                    }
                } catch {
                    runsFailure = runsFailure ?? error.localizedDescription
                    continue
                }
                do {
                    if fileManager.fileExists(atPath: place.samples.path) {
                        try fileManager.removeItem(at: place.samples)
                    }
                } catch {
                    samplesLeft += lineCount(at: place.samples)
                    samplesFailure = samplesFailure ?? error.localizedDescription
                }
            }
            return Self.outcome(
                runsWritten: runsWritten, runsFailure: runsFailure,
                samplesLeft: samplesLeft, samplesFailure: samplesFailure)
        }
    }

    /// The one outcome of a pass over both places: a runs file that could not be rewritten
    /// outranks samples left behind, and is `nothingWritten` only when no runs file was.
    private static func outcome(
        runsWritten: Bool, runsFailure: String?, samplesLeft: Int, samplesFailure: String?
    ) -> DeleteOutcome {
        if let runsFailure {
            return runsWritten ? .runsLeftBehind(reason: runsFailure) : .nothingWritten(reason: runsFailure)
        }
        if let samplesFailure { return .samplesLeftBehind(rows: samplesLeft, reason: samplesFailure) }
        return .removed
    }

    /// The run ids a runs file holds — read on their own, so a line on a provider this build
    /// does not know still counts as the place of its samples.
    private func runIDs(at url: URL) -> Set<UUID> {
        struct RunID: Decodable { let id: UUID }
        return Set((decodeLines(at: url) as [RunID]).map(\.id))
    }

    // MARK: - Internals


    private func appendLine<T: Encodable>(for value: T, to url: URL) {
        // Best-effort, and shared: the body this store's doc admits copying from
        // `ToolCallLogger` now has ONE home (`JSONLFileLog`), which also owns the
        // per-file serialization.
        JSONLFileLog.append(
            value, to: url, encoder: encoder, fileManager: fileManager,
            directoryAttributes: NTMSRepository.internalDirAttributes)
    }

    private func decodeLines<T: Decodable>(at url: URL) -> [T] {
        JSONLFileLog.decodeLines(T.self, from: url, decoder: decoder, fileManager: fileManager)
    }

    /// How one file's pass went: how many lines matched, and why the rewrite failed if it did.
    private struct LinePass {
        var matched = 0
        var failure: String?
    }

    /// Drops the lines whose decoded value matches, keeping every line that does NOT decode —
    /// byte for byte, in place. The undecodable branch is the point: `decodeLines` treats a line
    /// it cannot read as absent, which is right for a reader and wrong for any rewrite — a row this
    /// build cannot parse is neither the row the person asked to remove nor one an eviction may
    /// rank. The one rewrite of either file, so every pass keeps what it cannot read.
    private func removeLines<T: Decodable>(
        at url: URL, matching shouldRemove: (T) -> Bool
    ) -> LinePass {
        guard let data = fileManager.contents(atPath: url.path),
              let text = String(data: data, encoding: .utf8)
        else { return LinePass() }

        var kept: [Substring] = []
        var pass = LinePass()
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let value = try? decoder.decode(T.self, from: Data(line.utf8)) else {
                kept.append(line)
                continue
            }
            if shouldRemove(value) { pass.matched += 1 } else { kept.append(line) }
        }
        guard pass.matched > 0 else { return pass }

        var body = Data()
        for line in kept {
            body.append(Data(line.utf8))
            body.append(0x0A)
        }
        do {
            try atomicWrite(body, to: url)
        } catch {
            pass.failure = error.localizedDescription
        }
        return pass
    }

    /// Lines currently in a file, for a failure message that has to say how many rows were left.
    private func lineCount(at url: URL) -> Int {
        guard let data = fileManager.contents(atPath: url.path),
              let text = String(data: data, encoding: .utf8)
        else { return 0 }
        return text.split(separator: "\n", omittingEmptySubsequences: true).count
    }

    /// Temp file plus `replaceItemAt`, never a truncate-in-place: a process that dies mid-write
    /// must leave the previous history intact, not an empty file.
    ///
    /// No directory bootstrap here: `JSONLFileLog.append` owns directory creation,
    /// and every rewrite path (`prune`, `delete`) early-returns unless rows exist —
    /// rows imply an append happened, which implies the directory does.
    private func atomicWrite(_ body: Data, to url: URL) throws {
        let temp = directory.appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).tmp", isDirectory: false)
        try body.write(to: temp, options: [.atomic])
        do {
            _ = try fileManager.replaceItemAt(
                url, withItemAt: temp, backupItemName: nil, options: [.usingNewMetadataOnly])
        } catch {
            // `replaceItemAt` refuses a target it cannot write; fall back the same way
            // `AtomicJSONStore` does rather than leaving an orphan temp behind.
            if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
            try fileManager.moveItem(at: temp, to: url)
        }
    }

    nonisolated deinit {}
}
