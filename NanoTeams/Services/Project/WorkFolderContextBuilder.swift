import Foundation

nonisolated struct WorkFolderContextInput: Hashable {
    struct FileExcerpt: Hashable {
        var path: String
        var content: String
        /// Matched one of `priorityNames` (README / manifest / entry point).
        /// The planner gives priority excerpts a larger share of the budget.
        var isPriority: Bool = false
        /// The raw read hit the byte window, so the file may continue past
        /// `content` and the true line count is unknown. Drives the honest
        /// "file continues" truncation marker instead of "first N of M lines".
        var wasReadCapped: Bool = false
    }

    var rootName: String
    var fileList: [String]
    var fileTypeCounts: [String: Int]
    var excerpts: [FileExcerpt]
}

struct WorkFolderContextBuilder {
    nonisolated private static let extraIgnoredDirectories: Set<String> = [".nanoteams", ".github", "build"]

    nonisolated private static let textExtensions: Set<String> = [
        "md", "markdown", "txt",
        "swift", "m", "mm", "h",
        "json", "yml", "yaml", "toml", "plist", "xcconfig",
        "js", "ts", "tsx", "css", "html", "xml",
        "py", "rb", "java", "kt", "go", "rs", "c", "cpp"
    ]

    nonisolated private static let priorityNames: [String] = [
        "README.md",
        "README.txt",
        "Package.swift",
        "NanoTeamsApp.swift",
        "ContentView.swift",
        "main.swift",
        "AppDelegate.swift",
        "Info.plist"
    ]

    nonisolated static func buildInput(
        workFolderRoot: URL,
        maxExcerpts: Int = 6,
        // Raw read window per excerpt. Generous (64 KB) because the planner
        // trims the excerpt down to first-N-lines under the model's context
        // budget — big-context models get long excerpts, small ones hit the
        // 50-line floor. Memory stays bounded at maxExcerpts × this.
        maxBytesPerExcerpt: Int = 65_536,
        fileManager: FileManager = .default
    ) -> WorkFolderContextInput {
        let basePath = workFolderRoot.standardizedFileURL.path
        let basePrefix = basePath.hasSuffix("/") ? basePath : (basePath + "/")

        guard let enumerator = fileManager.enumerator(
            at: workFolderRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return WorkFolderContextInput(
                rootName: workFolderRoot.lastPathComponent,
                fileList: [],
                fileTypeCounts: [:],
                excerpts: []
            )
        }

        var scanState = FolderScanState(basePrefix: basePrefix)
        for case let url as URL in enumerator {
            scanState.visit(url: url, enumerator: enumerator)
        }

        var collector = ExcerptCollector(
            basePrefix: basePrefix,
            maxExcerpts: maxExcerpts,
            maxBytesPerExcerpt: maxBytesPerExcerpt
        )
        for name in priorityNames {
            if let url = scanState.filesByName[name] {
                collector.add(from: url, isPriority: true)
            }
        }
        for url in scanState.excerptCandidates {
            if collector.isFull { break }
            collector.add(from: url, isPriority: false)
        }

        return WorkFolderContextInput(
            rootName: workFolderRoot.lastPathComponent,
            fileList: scanState.fileList.sorted(),
            fileTypeCounts: scanState.fileTypeCounts,
            excerpts: collector.excerpts
        )
    }

    nonisolated private struct FolderScanState {
        let basePrefix: String
        var fileList: [String] = []
        var fileTypeCounts: [String: Int] = [:]
        var filesByName: [String: URL] = [:]
        var excerptCandidates: [URL] = []

        mutating func visit(url: URL, enumerator: FileManager.DirectoryEnumerator) {
            let relativePath = url.standardizedFileURL.path.replacingOccurrences(of: basePrefix, with: "")
            guard !relativePath.isEmpty else { return }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values?.isDirectory == true {
                visitDirectory(url: url, relativePath: relativePath, enumerator: enumerator)
                return
            }
            guard values?.isRegularFile == true else { return }
            recordRegularFile(url: url, relativePath: relativePath)
        }

        private mutating func visitDirectory(
            url: URL,
            relativePath: String,
            enumerator: FileManager.DirectoryEnumerator
        ) {
            let name = url.lastPathComponent
            if WalkSkipRules.shouldSkip(name: name) || extraIgnoredDirectories.contains(name) {
                enumerator.skipDescendants()
                return
            }
            if isPackageDirectory(name) {
                fileList.append(relativePath)
                enumerator.skipDescendants()
            }
        }

        private func isPackageDirectory(_ name: String) -> Bool {
            name.hasSuffix(".xcodeproj") || name.hasSuffix(".xcworkspace") || name.hasSuffix(".xcassets")
        }

        private mutating func recordRegularFile(url: URL, relativePath: String) {
            let fileExtension = url.pathExtension.lowercased()
            if !fileExtension.isEmpty {
                fileTypeCounts[fileExtension, default: 0] += 1
            }
            fileList.append(relativePath)
            if filesByName[url.lastPathComponent] == nil {
                filesByName[url.lastPathComponent] = url
            }
            if textExtensions.contains(fileExtension) {
                excerptCandidates.append(url)
            }
        }
    }

    nonisolated private struct ExcerptCollector {
        let basePrefix: String
        let maxExcerpts: Int
        let maxBytesPerExcerpt: Int
        var excerpts: [WorkFolderContextInput.FileExcerpt] = []
        var usedPaths: Set<String> = []
        var usedFilenames: Set<String> = []

        var isFull: Bool { excerpts.count >= maxExcerpts }

        mutating func add(from url: URL, isPriority: Bool) {
            guard !isFull else { return }
            let relativePath = url.standardizedFileURL.path.replacingOccurrences(of: basePrefix, with: "")
            let filename = url.lastPathComponent
            guard !usedPaths.contains(relativePath), !usedFilenames.contains(filename) else { return }
            guard let read = WorkFolderContextBuilder.readExcerpt(from: url, maxBytes: maxBytesPerExcerpt) else { return }
            excerpts.append(WorkFolderContextInput.FileExcerpt(
                path: relativePath,
                content: read.content,
                isPriority: isPriority,
                wasReadCapped: read.wasReadCapped
            ))
            usedPaths.insert(relativePath)
            usedFilenames.insert(filename)
        }
    }

    /// Reads up to `maxBytes` of `url` as UTF-8 text. `wasReadCapped` is true
    /// when the read filled the whole window (the file may continue past it),
    /// so the planner can mark the excerpt honestly. `nil` for unreadable /
    /// empty / non-UTF-8 files (unchanged contract).
    nonisolated private static func readExcerpt(
        from url: URL,
        maxBytes: Int
    ) -> (content: String, wasReadCapped: Bool)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard let dataChunk = try? handle.read(upToCount: maxBytes) else { return nil }
        guard !dataChunk.isEmpty else { return nil }
        let wasReadCapped = dataChunk.count >= maxBytes
        guard var text = decodeUTF8TrimmingPartialTail(dataChunk) else { return nil }

        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : (text, wasReadCapped)
    }

    /// Decodes `data` as UTF-8. If the read terminated mid-multibyte-sequence
    /// (the cap fell inside a 2/3/4-byte codepoint — common with Cyrillic,
    /// CJK, or emoji at offset `maxBytes`), strict UTF-8 decode returns nil
    /// and the whole excerpt would be lost. Falls back by trimming up to 3
    /// trailing bytes — the maximum continuation tail. Non-UTF-8 files still
    /// return nil after exhausting the budget (no regression).
    nonisolated private static func decodeUTF8TrimmingPartialTail(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8) { return s }
        let maxDrop = min(3, data.count - 1)
        guard maxDrop >= 1 else { return nil }
        for drop in 1...maxDrop {
            if let s = String(data: data.prefix(data.count - drop), encoding: .utf8) {
                return s
            }
        }
        return nil
    }
}
