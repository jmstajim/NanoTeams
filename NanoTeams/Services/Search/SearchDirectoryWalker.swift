import Foundation

/// The directory walk, separated from the scan it used to interleave with.
///
/// `SearchExecutor.run` used to walk and grep in ONE recursive function: `searchDirectory`
/// called `searchFile` inline, so the order of everything the run accumulates — matches,
/// `skipped`, the `visitedPaths` roster, `dirsEnumerated` — was the DFS order and nothing had
/// to say so. Scanning several files at once breaks that: the walk now runs AHEAD of the scan,
/// and something has to remember where each side effect belonged.
///
/// That something is this type. It emits an ordered stream of `Step`s and performs only the
/// walk's own side effects (roster admission, directory counting); the driver replays the
/// stream in emission order and merges each candidate's scan result at its own position. Two
/// consequences the design exists for:
///
/// - **`skipped` keeps its exact interleaving.** A walk-side skip ("symlink points outside the
///   work folder") lands BETWEEN the scan-side skips of its neighbouring files, because its
///   position is a `Step` index rather than an append to a shared array. Collecting walk skips
///   and scan skips into two lists and concatenating would move every walk skip to one end —
///   observable, and pinned by three existing characterization tests.
/// - **A speculative tail can be rolled back exactly.** Each `Step` carries the walk counters
///   as of just after it, so when the merge stops at the candidate that fills the page budget,
///   `dirsEnumerated` and the roster revert to what the sequential walk would have had at that
///   moment — not to what the walk actually raced ahead to.
///
/// Cancellation is inherited, not flagged: the driver's task group makes the scans children of
/// the search task, and `next()` checks `Task.isCancelled` where the recursive walk did.
nonisolated struct SearchDirectoryWalker {

    // MARK: - Emission

    /// One thing the walk did, in the order it did it.
    enum WalkEvent {
        /// A file the walk would have grepped. The driver owns the scan.
        case candidate(url: URL, relativePath: String)
        /// A walk-side omission — an alias/cycle, or a symlink leaving the work folder.
        /// Scan-side omissions (unreadable, oversize, binary) ride the candidate's own result.
        case skip(SkippedFile)
    }

    /// An event plus the walk counters as of just after it — the rollback anchor.
    struct Step {
        let event: WalkEvent
        /// `stats.dirsEnumerated` after this event. NOT the walker's final value: on an early
        /// exit the sequential walk would never have enumerated the directories the speculative
        /// read-ahead already opened.
        let dirsEnumerated: Int
        /// `visitedPaths.count` after this event, so the roster can be truncated to the same
        /// point. The roster feeds `filename_matches`, so an over-long one is user-visible.
        let rosterCount: Int
    }

    /// Where the walk starts. Mirrors the two drive modes `SearchExecutor.run` supports.
    ///
    /// A third, `constrainedFile(relativePath:)`, carried an explicit file list with no
    /// recursion — the exploratory path's posting-intersection narrowing. It went with the
    /// postings (2026-09-11): the index no longer records WHERE a word is, so there is no list
    /// to constrain to, and the grep it narrowed was running over the same terms anyway.
    enum Root {
        /// A `paths` entry or the work-folder root: a directory to descend, or a named file.
        case entry(url: URL)
    }

    // MARK: - Walk scope

    private let fileManager: FileManager
    private let workFolderRoot: URL
    /// The root's REAL path for the symlink-containment check — a string compared as text, which
    /// is the only form that answers for a target that does not exist. URL normalisation strips
    /// `/private` from an existing path and keeps it on a missing one, so the two sides disagree
    /// exactly when the link dangles (#384).
    private let canonicalRootReal: String
    private let internalCanonicalReal: String?
    private let internalRelPrefix: String?
    private let hidden: Hidden
    private let compiledGlob: CompiledGlob?
    /// List mode enumerates instead of grepping, so the walker owns its own stop condition
    /// (`rosterTruncated`) rather than waiting on a budget the driver computes from matches.
    private let listMode: Bool
    /// In list mode the roster IS the result, so the walk halts one candidate past the cap.
    private let collectTarget: Int
    /// Excludes the top-level `.nanoteams` directory during unscoped real-work-folder walks.
    private let skipTopLevelNanoteams: Bool

    // MARK: - Walk state

    private var roots: [Root]
    private var rootCursor = 0
    private var stack: [Frame] = []
    private var pending: [Step] = []
    private var pendingCursor = 0
    private var finished = false

    /// Canonical paths of directories already entered — the cycle guard.
    private var visitedDirs: Set<String> = []
    private var visitedSet: Set<String> = []

    /// Files the walk enumerated and would have grepped, in walk order.
    private(set) var visitedPaths: [String] = []
    /// Set once list mode discovers a distinct candidate BEYOND the cap.
    private(set) var rosterTruncated = false
    private(set) var dirsEnumerated = 0
    /// The walk stopped because the enclosing task was cancelled, not because it ran out.
    private(set) var wasCancelled = false

    private struct Frame {
        let relativePath: String
        let entries: [(name: String, url: URL, isDir: Bool)]
        var index = 0
    }

    /// The resolver the search runs under, asked about one entry at a time: a credential store
    /// or an agent token inside the work folder is walked past silently, like the
    /// internal directory (#375).
    ///
    /// Every entry is judged by its REAL path, which is what `list_files` does and what the
    /// relative-path rule this replaces could not do: a link to a non-hidden ANCESTOR of a
    /// hidden location (`AAlink -> ~/Library/Application Support`) gives its whole subtree
    /// fresh name chains that match no hidden path, and the token file under it was grepped
    /// and indexed (#376).
    struct Hidden {
        let resolver: SandboxPathResolver?
        /// The whole work folder is hidden: walk nothing.
        let hidesRoot: Bool

        init(resolver: SandboxPathResolver?) {
            self.resolver = resolver
            self.hidesRoot = resolver?.hidesRoot ?? false
        }

        /// `true` when the entry at this REAL path may be walked. No resolver (the walk's own
        /// tests) permits everything, as it did before there was one.
        func permits(realPath: String) -> Bool {
            resolver?.permits(canonicalPath: realPath) ?? true
        }

        func hides(realPath: String) -> Bool {
            resolver?.hides(canonicalPath: realPath) ?? false
        }
    }

    // MARK: - Init

    init(
        fileManager: FileManager,
        workFolderRoot: URL,
        canonicalRootReal: String,
        internalCanonicalReal: String?,
        internalRelPrefix: String?,
        hidden: Hidden = Hidden(resolver: nil),
        compiledGlob: CompiledGlob?,
        listMode: Bool,
        collectTarget: Int,
        roots: [Root],
        skipTopLevelNanoteams: Bool = false
    ) {
        self.fileManager = fileManager
        self.workFolderRoot = workFolderRoot
        self.canonicalRootReal = canonicalRootReal
        self.internalCanonicalReal = internalCanonicalReal
        self.internalRelPrefix = internalRelPrefix
        self.hidden = hidden
        self.compiledGlob = compiledGlob
        self.listMode = listMode
        self.collectTarget = collectTarget
        self.skipTopLevelNanoteams = skipTopLevelNanoteams
        self.roots = hidden.hidesRoot ? [] : roots
    }

    // MARK: - Iteration

    /// The next thing the walk did, or `nil` once it is done.
    ///
    /// One `advance()` performs one unit of walk work — an entry, a root, a frame pop — and
    /// queues whatever events that produced. Splitting emission from advancement is what lets a
    /// single directory contribute several skips (its symlink-outside entries) ahead of any of
    /// its files, exactly as the recursive version appended them before its entry loop ran.
    mutating func next() -> Step? {
        while true {
            if pendingCursor < pending.count {
                let step = pending[pendingCursor]
                pendingCursor += 1
                if pendingCursor == pending.count {
                    pending.removeAll(keepingCapacity: true)
                    pendingCursor = 0
                }
                return step
            }
            if finished { return nil }
            advance()
        }
    }

    // MARK: - Private

    private mutating func enqueue(_ event: WalkEvent) {
        pending.append(Step(
            event: event, dirsEnumerated: dirsEnumerated, rosterCount: visitedPaths.count))
    }

    /// Central roster gate: dedups on insert and, in list mode, enforces the result cap.
    /// Returns true when `path` was newly admitted. At capacity the first distinct over-cap
    /// candidate flips `rosterTruncated`, which halts the walk — nothing past the cap is added.
    private mutating func admitToRoster(_ path: String) -> Bool {
        guard visitedSet.insert(path).inserted else { return false }
        if listMode && visitedPaths.count >= collectTarget {
            rosterTruncated = true
            return false
        }
        visitedPaths.append(path)
        return true
    }

    /// List mode is the only mode whose stop condition the walker can evaluate on its own.
    /// In content mode the driver owns the stop, because it depends on matches the walk cannot
    /// see; the walker simply keeps producing and the driver rolls the tail back.
    private var shouldStop: Bool { listMode && rosterTruncated }

    private mutating func advance() {
        if shouldStop {
            finished = true
            return
        }
        if Task.isCancelled {
            wasCancelled = true
            finished = true
            return
        }

        if var frame = stack.popLast() {
            advance(frame: &frame)
            return
        }
        guard rootCursor < roots.count else {
            finished = true
            return
        }
        let root = roots[rootCursor]
        rootCursor += 1
        switch root {
        case .entry(let url): admitRootEntry(url)
        }
    }

    /// One entry of the frame on top of the stack. The frame is popped by the caller and pushed
    /// back unless it is exhausted, so a directory descended into lands ABOVE its parent.
    private mutating func advance(frame: inout Frame) {
        guard frame.index < frame.entries.count else { return }
        let entry = frame.entries[frame.index]
        frame.index += 1
        let parentRelativePath = frame.relativePath
        stack.append(frame)

        guard let itemPath = permittedRelativePath(
            for: entry, parentRelativePath: parentRelativePath) else { return }
        if entry.isDir {
            advanceDirectoryEntry(entry, itemPath: itemPath)
            return
        }
        admitCandidateIfMatching(entry, itemPath: itemPath)
    }

    private func permittedRelativePath(
        for entry: (name: String, url: URL, isDir: Bool), parentRelativePath: String
    ) -> String? {
        guard !WalkSkipRules.shouldSkip(name: entry.name) else { return nil }
        if skipTopLevelNanoteams, parentRelativePath.isEmpty, entry.isDir,
           entry.name == NTMSPaths.nanoteamsDirName {
            return nil
        }
        let itemPath = parentRelativePath.isEmpty ? entry.name : "\(parentRelativePath)/\(entry.name)"
        if let prefix = internalRelPrefix,
           itemPath == prefix || itemPath.hasPrefix(prefix + "/") {
            return nil
        }
        return itemPath
    }

    private mutating func advanceDirectoryEntry(
        _ entry: (name: String, url: URL, isDir: Bool), itemPath: String
    ) {
        if (entry.name as NSString).pathExtension.lowercased() == "rtfd" {
            admitCandidateIfMatching(entry, itemPath: itemPath)
            return
        }
        enterDirectory(at: entry.url, relativePath: itemPath)
    }

    private mutating func admitCandidateIfMatching(
        _ entry: (name: String, url: URL, isDir: Bool), itemPath: String
    ) {
        guard compiledGlob?.matches(entry.name) ?? true else { return }
        guard admitToRoster(itemPath), !listMode else { return }
        enqueue(.candidate(url: entry.url, relativePath: itemPath))
    }

    private mutating func enterDirectory(at url: URL, relativePath: String) {
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard visitedDirs.insert(canonical).inserted else {
            enqueue(.skip(SkippedFile(
                path: relativePath.isEmpty ? "." : relativePath,
                reason: "symlink already visited under another path (alias or cycle)"
            )))
            return
        }
        guard let urls = try? fileManager.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey], options: []
        ) else { return }
        dirsEnumerated += 1

        var entries: [(name: String, url: URL, isDir: Bool)] = []
        entries.reserveCapacity(urls.count)
        let realDir = SandboxPathResolver.canonicalPath(url.path)
        for itemURL in urls {
            if let entry = resolveDirectoryEntry(itemURL, realDir: realDir, relativePath: relativePath) {
                entries.append(entry)
            }
        }
        entries.sort { $0.name < $1.name }
        stack.append(Frame(relativePath: relativePath, entries: entries))
    }

    private mutating func resolveDirectoryEntry(
        _ itemURL: URL, realDir: String, relativePath: String
    ) -> (name: String, url: URL, isDir: Bool)? {
        guard let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              let isDir = values.isDirectory else { return nil }
        let name = itemURL.lastPathComponent
        guard hidden.permits(realPath: (realDir as NSString).appendingPathComponent(name)) else { return nil }
        guard values.isSymbolicLink == true else {
            return (name, itemURL, isDir)
        }
        return resolveSymlinkEntry(itemURL, name: name, relativePath: relativePath)
    }

    private mutating func resolveSymlinkEntry(
        _ itemURL: URL, name: String, relativePath: String
    ) -> (name: String, url: URL, isDir: Bool)? {
        var targetIsDir: ObjCBool = false
        guard fileManager.fileExists(atPath: itemURL.path, isDirectory: &targetIsDir) else { return nil }
        let realTarget = SandboxPathResolver.canonicalPath(itemURL.path)
        if let internalCanonicalReal,
           SandboxPathResolver.isWithin(realPath: realTarget, realContainer: internalCanonicalReal) {
            return nil
        }
        if hidden.hides(realPath: realTarget) { return nil }
        guard SandboxPathResolver.isWithin(realPath: realTarget, realContainer: canonicalRootReal) else {
            enqueue(.skip(SkippedFile(
                path: relativePath.isEmpty ? name : "\(relativePath)/\(name)",
                reason: "symlink points outside the work folder"
            )))
            return nil
        }
        return (name, URL(fileURLWithPath: realTarget), targetIsDir.boolValue)
    }

    private mutating func admitRootEntry(_ dir: URL) {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: dir.path, isDirectory: &isDir) else { return }
        let rel = dir.path.replacingOccurrences(of: workFolderRoot.path + "/", with: "")
        // RTFD is a file-bundle directory — treat as a single document even when named in `paths`.
        let isRTFDBundle = isDir.boolValue && dir.pathExtension.lowercased() == "rtfd"
        if isDir.boolValue && !isRTFDBundle {
            enterDirectory(at: dir, relativePath: rel == dir.path ? "" : rel)
            return
        }
        // Apply `file_glob` uniformly: a single-file `paths` entry is filtered by the glob just
        // like a file found in a directory walk, so a non-matching named file doesn't slip past.
        guard compiledGlob?.matches(dir.lastPathComponent) ?? true else { return }
        // Mirror the dir-walk: also feed single-file `paths` entries into the roster so filename
        // matching sees them. Without this, `paths: ["foo.swift"]` would silently omit the only
        // candidate from the filename-match scan. No stop gate here: list mode is already
        // bounded by `admitToRoster`, and an explicitly-named file stays visible for filename
        // matching even once the content budget is full.
        if admitToRoster(rel), !listMode {
            enqueue(.candidate(url: dir, relativePath: rel))
        }
    }
}
