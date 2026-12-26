import Foundation

/// Targeted discovery of agent skills / commands. Unlike `AgentInstructionsScanner`
/// (a whole-tree walk for files that can live at any depth), skills live only
/// under a fixed set of dot-dir roots, so this probes those roots directly — plus
/// two manifest/tree-shaped sources that don't fit the fixed-subpath table:
/// enabled Claude Code **plugin** skills (`~/.claude/plugins`, resolved via the
/// installed-plugins manifest) and **loose** `SKILL.md` files anywhere in the open
/// work folder (e.g. a `DesignSystem/SKILL.md` outside `.claude/skills`).
///
/// **Deliberate delta from `AgentInstructionsScanner`: no symlink-escape guard.**
/// That guard exists because the sandboxed `read_file` tool would refuse a path
/// resolving outside the work folder. Here the *app* reads the file and inlines
/// its content at pick time — the LLM never dereferences the path — and dotfile
/// setups routinely symlink `~/.claude` → `~/dotfiles/claude`, so enforcing
/// containment would silently hide legitimate skills.
nonisolated enum AgentSkillsScanner {

    /// One well-known source convention. Extensible: adding an agent = appending
    /// a literal here.
    nonisolated struct SourceSpec: Sendable {
        enum Layout: Sendable {
            case skillDirectories            // recursive: any `<dir>/SKILL.md` below the root
            case markdownTree                // recursive **/*.md, "/"→":" names
            case flatFiles(suffix: String)   // top-level *<suffix>
            case tomlTree                    // recursive **/*.toml, "/"→":" names
        }
        let agentID: String
        let agentLabel: String
        let kindLabel: String
        /// Path relative to the work-folder root; nil = no project convention.
        let projectSubpath: String?
        /// Path relative to the home dir; nil = no global convention.
        let globalSubpath: String?
        let layout: Layout
    }

    static let sources: [SourceSpec] = [
        .init(agentID: "claude-skill", agentLabel: "Claude Code", kindLabel: "Skill",
              projectSubpath: ".claude/skills", globalSubpath: ".claude/skills",
              layout: .skillDirectories),
        .init(agentID: "claude-command", agentLabel: "Claude Code", kindLabel: "Command",
              projectSubpath: ".claude/commands", globalSubpath: ".claude/commands",
              layout: .markdownTree),
        .init(agentID: "codex-prompt", agentLabel: "Codex", kindLabel: "Prompt",
              projectSubpath: ".codex/prompts", globalSubpath: ".codex/prompts",
              layout: .flatFiles(suffix: ".md")),
        .init(agentID: "codex-skill", agentLabel: "Codex", kindLabel: "Skill",
              projectSubpath: ".codex/skills", globalSubpath: ".codex/skills",
              layout: .skillDirectories),
        .init(agentID: "cursor-command", agentLabel: "Cursor", kindLabel: "Command",
              projectSubpath: ".cursor/commands", globalSubpath: ".cursor/commands",
              layout: .flatFiles(suffix: ".md")),
        .init(agentID: "gemini-command", agentLabel: "Gemini CLI", kindLabel: "Command",
              projectSubpath: ".gemini/commands", globalSubpath: ".gemini/commands",
              layout: .tomlTree),
        .init(agentID: "copilot-prompt", agentLabel: "GitHub Copilot", kindLabel: "Prompt",
              projectSubpath: ".github/prompts", globalSubpath: nil,
              layout: .flatFiles(suffix: ".prompt.md")),
        .init(agentID: "windsurf-workflow", agentLabel: "Windsurf", kindLabel: "Workflow",
              projectSubpath: ".windsurf/workflows",
              globalSubpath: ".codeium/windsurf/global_workflows",
              layout: .flatFiles(suffix: ".md")),
        .init(agentID: "opencode-command", agentLabel: "OpenCode", kindLabel: "Command",
              projectSubpath: ".opencode/command", globalSubpath: ".config/opencode/command",
              layout: .flatFiles(suffix: ".md")),
    ]

    /// Max directory depth below any recursive root (`skillDirectories` /
    /// `markdownTree` / `tomlTree` / plugin + loose-project walks).
    private static let maxTreeDepth = 6
    /// Bytes probed for metadata — frontmatter/TOML keys sit at the top of the file.
    private static let probeBytes = 8192

    /// AgentIDs for the non-table (manifest/tree) sources.
    private static let pluginAgentID = "claude-plugin-skill"
    private static let pluginCommandAgentID = "claude-plugin-command"
    private static let looseProjectAgentID = "project-skill"

    /// Discovers skills. `projectRoot == nil` (default-storage mode) scans only
    /// the global roots (plus plugins enabled at the user level). `homeDirectory`
    /// is injectable for tests. Ordering is deterministic: sources-table order →
    /// project before global → name ascending; then loose project skills, then
    /// enabled plugin skills. A physical file is never listed twice (dedup by id
    /// and by canonical file path).
    static func scan(
        projectRoot: URL?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> AgentSkillsSnapshot {
        var accumulator = UniqueSkillsAccumulator()
        for spec in sources {
            for origin in [AgentSkillOrigin.project, .global] {
                if let items = collectConventionSource(
                    spec: spec, origin: origin, projectRoot: projectRoot,
                    homeDirectory: homeDirectory, fileManager: fileManager
                ) {
                    accumulator.append(items)
                }
            }
        }
        if let projectRoot {
            accumulator.append(collectLooseProjectSkills(projectRoot: projectRoot, fileManager: fileManager))
        }
        accumulator.append(collectClaudePluginItems(
            projectRoot: projectRoot, homeDirectory: homeDirectory, fileManager: fileManager))
        return AgentSkillsSnapshot(items: accumulator.items)
    }

    private struct UniqueSkillsAccumulator {
        var items: [AgentSkillsSnapshot.Item] = []
        var seenIDs: Set<String> = []
        var seenFileURLs: Set<String> = []

        mutating func append(_ newItems: [AgentSkillsSnapshot.Item]) {
            for item in newItems {
                let canonical = item.fileURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard !seenIDs.contains(item.id), !seenFileURLs.contains(canonical) else { continue }
                seenIDs.insert(item.id)
                seenFileURLs.insert(canonical)
                items.append(item)
            }
        }
    }

    private static func collectConventionSource(
        spec: SourceSpec,
        origin: AgentSkillOrigin,
        projectRoot: URL?,
        homeDirectory: URL,
        fileManager: FileManager
    ) -> [AgentSkillsSnapshot.Item]? {
        let base: URL? = origin == .project ? projectRoot : homeDirectory
        let subpath: String? = origin == .project ? spec.projectSubpath : spec.globalSubpath
        guard let base, let subpath else { return nil }
        let rootURL = base.appendingPathComponent(subpath).standardizedFileURL
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        return collect(spec: spec, origin: origin, rootURL: rootURL, subpath: subpath, fileManager: fileManager)
    }

    /// Reads a picked skill's FULL content, fresh and uncapped (no size limit —
    /// per-product preference). Returns nil for a missing / non-UTF-8 / empty file.
    static func readFullContent(at url: URL) -> String? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Per-source collection

    private static func collect(
        spec: SourceSpec,
        origin: AgentSkillOrigin,
        rootURL: URL,
        subpath: String,
        fileManager: FileManager
    ) -> [AgentSkillsSnapshot.Item] {
        var items: [AgentSkillsSnapshot.Item] = []
        for entry in enumerateFiles(layout: spec.layout, rootURL: rootURL, fileManager: fileManager) {
            let displayPath = origin == .project ? "\(subpath)/\(entry.relPath)" : "~/\(subpath)/\(entry.relPath)"
            if let item = buildCollectedItem(
                entry: entry, spec: spec, origin: origin, displayPath: displayPath
            ) {
                items.append(item)
            }
        }
        return items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func buildCollectedItem(
        entry: Entry,
        spec: SourceSpec,
        origin: AgentSkillOrigin,
        displayPath: String
    ) -> AgentSkillsSnapshot.Item? {
        if case .skillDirectories = spec.layout {
            return buildSkillItem(
                fileURL: entry.fileURL, relPath: entry.relPath, fallbackName: leafDirName(entry.relPath),
                agentID: spec.agentID, agentLabel: spec.agentLabel, kindLabel: spec.kindLabel,
                origin: origin, displayPath: displayPath)
        }
        guard let probe = probeText(at: entry.fileURL),
              let (name, description) = extractFileSkillMetadata(
                  layout: spec.layout, entry: entry, probe: probe),
              !name.isEmpty else { return nil }
        return .init(
            id: "\(spec.agentID)|\(origin.rawValue)|\(entry.relPath)",
            name: name, description: description, agentID: spec.agentID,
            agentLabel: spec.agentLabel, kindLabel: spec.kindLabel, origin: origin,
            fileURL: entry.fileURL, displayPath: displayPath)
    }

    private static func extractFileSkillMetadata(
        layout: SourceSpec.Layout, entry: Entry, probe: String
    ) -> (name: String, description: String?)? {
        switch layout {
        case .flatFiles(let suffix):
            let name: String
            name = String(entry.relPath.dropLast(suffix.count))
            return (name, SkillMetadataExtractor.frontmatterFields(["description"], in: probe)["description"])
        case .markdownTree:
            return (
                namespacedName(entry.relPath, ext: ".md"),
                SkillMetadataExtractor.frontmatterFields(["description"], in: probe)["description"]
            )
        case .tomlTree:
            return (namespacedName(entry.relPath, ext: ".toml"), SkillMetadataExtractor.tomlDescription(in: probe))
        case .skillDirectories:
            return nil
        }
    }

    /// Builds a skill item from a `SKILL.md`: probes the leading bytes, prefers a
    /// frontmatter `name`, else `fallbackName`. Returns nil for a non-UTF-8 / empty
    /// file or an empty resolved name.
    private static func buildSkillItem(
        fileURL: URL, relPath: String, fallbackName: String,
        agentID: String, agentLabel: String, kindLabel: String,
        origin: AgentSkillOrigin, displayPath: String
    ) -> AgentSkillsSnapshot.Item? {
        guard let probe = probeText(at: fileURL) else { return nil }
        let fm = SkillMetadataExtractor.frontmatterFields(["name", "description"], in: probe)
        let name = fm["name"] ?? fallbackName
        guard !name.isEmpty else { return nil }
        return .init(
            id: "\(agentID)|\(origin.rawValue)|\(relPath)",
            name: name, description: fm["description"], agentID: agentID,
            agentLabel: agentLabel, kindLabel: kindLabel, origin: origin,
            fileURL: fileURL, displayPath: displayPath
        )
    }

    private struct Entry {
        let relPath: String   // relative to the source root
        let fileURL: URL
    }

    private static func enumerateFiles(layout: SourceSpec.Layout, rootURL: URL, fileManager: FileManager) -> [Entry] {
        switch layout {
        case .skillDirectories:
            return walkSkillDirs(rootURL: rootURL, fileManager: fileManager)

        case .flatFiles(let suffix):
            guard let children = try? fileManager.contentsOfDirectory(atPath: rootURL.path) else { return [] }
            var entries: [Entry] = []
            let lowerSuffix = suffix.lowercased()
            for name in children.sorted() where !WalkSkipRules.shouldSkip(name: name) {
                guard name.lowercased().hasSuffix(lowerSuffix) else { continue }
                let fileURL = rootURL.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fileManager.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else { continue }
                entries.append(Entry(relPath: name, fileURL: fileURL))
            }
            return entries

        case .markdownTree:
            return walkTree(rootURL: rootURL, ext: ".md", fileManager: fileManager)
        case .tomlTree:
            return walkTree(rootURL: rootURL, ext: ".toml", fileManager: fileManager)
        }
    }

    /// Recursively finds skill directories below `rootURL`. A directory that
    /// directly contains a regular-file `SKILL.md` **is** a skill — it is emitted
    /// and NOT descended into (so a skill's own internal example/resource
    /// `SKILL.md` never surfaces). The root itself is never a skill; only its
    /// descendants. Hidden convention dirs (`.system`, `.agents`) are traversed —
    /// they are not in `WalkSkipRules`. Bounded depth + symlink-cycle guard.
    /// `extraSkips` are directory names skipped at every level (used by the
    /// loose-project walk to exclude `.claude` / `.nanoteams`).
    private static func walkSkillDirs(rootURL: URL, extraSkips: Set<String> = [], fileManager: FileManager) -> [Entry] {
        var results: [Entry] = []
        var visited: Set<String> = []
        recurseSkillDirs(
            dir: rootURL, relPrefix: "", depth: 0, extraSkips: extraSkips,
            fileManager: fileManager, visited: &visited, results: &results)
        return results
    }

    private static func recurseSkillDirs(
        dir: URL,
        relPrefix: String,
        depth: Int,
        extraSkips: Set<String>,
        fileManager: FileManager,
        visited: inout Set<String>,
        results: inout [Entry]
    ) {
        guard depth <= maxTreeDepth else { return }
        let canonical = dir.resolvingSymlinksInPath().standardizedFileURL.path
        guard visited.insert(canonical).inserted else { return }
        if !relPrefix.isEmpty, let skillFile = directSkillFile(in: dir, fileManager: fileManager) {
            results.append(Entry(relPath: "\(relPrefix)/SKILL.md", fileURL: skillFile))
            return
        }
        guard let children = try? fileManager.contentsOfDirectory(atPath: dir.path) else { return }
        for name in children.sorted()
            where !WalkSkipRules.shouldSkip(name: name) && !extraSkips.contains(name) {
            let childURL = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: childURL.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let relative = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
            recurseSkillDirs(
                dir: childURL, relPrefix: relative, depth: depth + 1, extraSkips: extraSkips,
                fileManager: fileManager, visited: &visited, results: &results)
        }
    }

    private static func directSkillFile(in dir: URL, fileManager: FileManager) -> URL? {
        let skillFile = dir.appendingPathComponent("SKILL.md")
        var fileIsDir: ObjCBool = false
        guard fileManager.fileExists(atPath: skillFile.path, isDirectory: &fileIsDir), !fileIsDir.boolValue else {
            return nil
        }
        return skillFile
    }

    /// Recursive collection of files ending in `ext`, bounded depth + symlink-cycle guard.
    private static func walkTree(rootURL: URL, ext: String, fileManager: FileManager) -> [Entry] {
        var results: [Entry] = []
        var visited: Set<String> = []
        let lowerExt = ext.lowercased()

        func recurse(_ dir: URL, _ relPrefix: String, _ depth: Int) {
            guard depth <= maxTreeDepth else { return }
            let canonical = dir.resolvingSymlinksInPath().standardizedFileURL.path
            guard !visited.contains(canonical) else { return }
            visited.insert(canonical)

            guard let children = try? fileManager.contentsOfDirectory(atPath: dir.path) else { return }
            for name in children.sorted() where !WalkSkipRules.shouldSkip(name: name) {
                let childURL = dir.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fileManager.fileExists(atPath: childURL.path, isDirectory: &isDir) else { continue }
                let rel = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                if isDir.boolValue {
                    recurse(childURL, rel, depth + 1)
                } else if name.lowercased().hasSuffix(lowerExt) {
                    results.append(Entry(relPath: rel, fileURL: childURL))
                }
            }
        }
        recurse(rootURL, "", 0)
        return results
    }

    // MARK: - Loose project skills

    /// Recursively finds `SKILL.md` files anywhere in the open work folder that
    /// aren't already covered by the `.claude/skills` source — e.g. a
    /// `DesignSystem/SKILL.md`. Skips `.claude` (its skills come from source #1)
    /// and `.nanoteams` wholesale (task attachments must never become skills, the
    /// same rule `AgentInstructionsScanner` applies). `WalkSkipRules` already
    /// excludes `node_modules`, `.build`, `DerivedData`, `Pods`, `vendor`, etc.
    private static func collectLooseProjectSkills(projectRoot: URL, fileManager: FileManager) -> [AgentSkillsSnapshot.Item] {
        // Skip every convention root (their skills come from the table sources) plus
        // .nanoteams — the loose walk exists only for SKILL.md outside those.
        var skips: Set<String> = [".nanoteams"]
        for spec in sources {
            if let top = spec.projectSubpath?.split(separator: "/").first { skips.insert(String(top)) }
        }

        var items: [AgentSkillsSnapshot.Item] = []
        for entry in walkSkillDirs(rootURL: projectRoot, extraSkips: skips, fileManager: fileManager) {
            if let item = buildSkillItem(
                fileURL: entry.fileURL, relPath: entry.relPath, fallbackName: leafDirName(entry.relPath),
                agentID: looseProjectAgentID, agentLabel: "Claude Code", kindLabel: "Skill",
                origin: .project, displayPath: entry.relPath
            ) {
                items.append(item)
            }
        }
        return items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - Claude plugin skills + commands

    /// Surfaces skills AND slash-commands from **enabled** Claude Code plugins.
    /// Mirrors Claude Code's own resolution instead of a blind `find`: read the
    /// enabled-plugins set from `.claude/settings.json` (work folder + user),
    /// resolve each plugin's already-version-pinned `installPath` from
    /// `installed_plugins.json` (so cache version-duplicates never double-list),
    /// then walk that plugin dir for `SKILL.md` (skills) and `commands/**/*.md`
    /// (commands, namespaced `<plugin>:<path>` so same-named commands across
    /// plugins stay distinct — the clip format keys staged-detection on name).
    /// Returns skills first, then commands, each name-sorted.
    private static func collectClaudePluginItems(
        projectRoot: URL?, homeDirectory: URL, fileManager: FileManager
    ) -> [AgentSkillsSnapshot.Item] {
        let enabled = enabledPluginKeys(projectRoot: projectRoot, homeDirectory: homeDirectory)
        guard !enabled.isEmpty else { return [] }
        let installPaths = pluginInstallPaths(homeDirectory: homeDirectory, fileManager: fileManager)
        let marketplaces = marketplaceLocations(homeDirectory: homeDirectory)
        var skills: [AgentSkillsSnapshot.Item] = []
        var commands: [AgentSkillsSnapshot.Item] = []

        for key in enabled.sorted() {
            guard let pluginDir = resolvePluginDir(
                key: key, installPaths: installPaths, marketplaces: marketplaces, fileManager: fileManager
            ) else { continue }
            let pluginShort = String(key.split(separator: "@").first ?? Substring(key))
            collectPluginSkills(
                key: key, pluginShort: pluginShort, pluginDir: pluginDir,
                fileManager: fileManager, into: &skills)
            collectPluginCommands(
                key: key, pluginShort: pluginShort, pluginDir: pluginDir,
                fileManager: fileManager, into: &commands)
        }
        let byName: (AgentSkillsSnapshot.Item, AgentSkillsSnapshot.Item) -> Bool = {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return skills.sorted(by: byName) + commands.sorted(by: byName)
    }

    private static func collectPluginSkills(
        key: String,
        pluginShort: String,
        pluginDir: URL,
        fileManager: FileManager,
        into skills: inout [AgentSkillsSnapshot.Item]
    ) {
        if let rootSkill = directSkillFile(in: pluginDir, fileManager: fileManager),
           let item = buildSkillItem(
               fileURL: rootSkill, relPath: "\(key)/SKILL.md", fallbackName: pluginShort,
               agentID: pluginAgentID, agentLabel: "Claude Code", kindLabel: "Plugin Skill",
               origin: .global, displayPath: "~/.claude/plugins/\(key)/SKILL.md") {
            skills.append(item)
        }
        for entry in walkSkillDirs(rootURL: pluginDir, fileManager: fileManager) {
            if let item = buildSkillItem(
                fileURL: entry.fileURL, relPath: "\(key)/\(entry.relPath)", fallbackName: leafDirName(entry.relPath),
                agentID: pluginAgentID, agentLabel: "Claude Code", kindLabel: "Plugin Skill",
                origin: .global, displayPath: "~/.claude/plugins/\(key)/\(entry.relPath)") {
                skills.append(item)
            }
        }
    }

    private static func collectPluginCommands(
        key: String,
        pluginShort: String,
        pluginDir: URL,
        fileManager: FileManager,
        into commands: inout [AgentSkillsSnapshot.Item]
    ) {
        let commandsDir = pluginDir.appendingPathComponent("commands")
        var cmdIsDir: ObjCBool = false
        guard fileManager.fileExists(atPath: commandsDir.path, isDirectory: &cmdIsDir), cmdIsDir.boolValue else { return }
        for entry in walkTree(rootURL: commandsDir, ext: ".md", fileManager: fileManager) {
            guard let probe = probeText(at: entry.fileURL) else { continue }
            let relPath = "\(key)/commands/\(entry.relPath)"
            commands.append(.init(
                id: "\(pluginCommandAgentID)|\(AgentSkillOrigin.global.rawValue)|\(relPath)",
                name: "\(pluginShort):\(namespacedName(entry.relPath, ext: ".md"))",
                description: SkillMetadataExtractor.frontmatterFields(["description"], in: probe)["description"],
                agentID: pluginCommandAgentID, agentLabel: "Claude Code", kindLabel: "Plugin Command",
                origin: .global, fileURL: entry.fileURL, displayPath: "~/.claude/plugins/\(relPath)"))
        }
    }

    /// `enabledPlugins` keys resolved to `true` across the settings files, merged
    /// with Claude Code's precedence (low → high: user-global `~/.claude/settings.json`
    /// → work-folder `settings.json` → `settings.local.json`), so a plugin turned
    /// OFF in a higher-precedence file overrides an ON in a lower one. Keys are
    /// `"<plugin>@<marketplace>"`. Read leniently per-key: a non-bool value (stray
    /// hand-edit / `null`) skips that one key, never drops the whole file.
    private static func enabledPluginKeys(projectRoot: URL?, homeDirectory: URL) -> Set<String> {
        var files: [URL] = [homeDirectory.appendingPathComponent(".claude/settings.json")]
        if let projectRoot {
            files.append(projectRoot.appendingPathComponent(".claude/settings.json"))
            files.append(projectRoot.appendingPathComponent(".claude/settings.local.json"))
        }

        var merged: [String: Bool] = [:]
        for file in files {
            guard let data = try? Data(contentsOf: file),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let plugins = object["enabledPlugins"] as? [String: Any] else { continue }
            for (key, value) in plugins {
                if let flag = value as? Bool { merged[key] = flag }  // later file overrides earlier
            }
        }
        return Set(merged.filter { $0.value }.map(\.key))
    }

    /// `"<plugin>@<marketplace>"` → the (first existing) version-pinned install dir
    /// from `~/.claude/plugins/installed_plugins.json`.
    private static func pluginInstallPaths(homeDirectory: URL, fileManager: FileManager) -> [String: URL] {
        let url = homeDirectory.appendingPathComponent(".claude/plugins/installed_plugins.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONCoderFactory.makeWireDecoder().decode(InstalledPluginsDTO.self, from: data) else { return [:] }

        var result: [String: URL] = [:]
        for (key, records) in decoded.plugins ?? [:] {
            for record in records {
                guard let path = record.installPath, !path.isEmpty else { continue }
                let dir = URL(fileURLWithPath: path)
                var isDir: ObjCBool = false
                if fileManager.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
                    result[key] = dir
                    break
                }
            }
        }
        return result
    }

    /// Marketplace name → its `installLocation` (fallback plugin-dir resolution
    /// when a plugin isn't in `installed_plugins.json`).
    private static func marketplaceLocations(homeDirectory: URL) -> [String: URL] {
        let url = homeDirectory.appendingPathComponent(".claude/plugins/known_marketplaces.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONCoderFactory.makeWireDecoder().decode([String: MarketplaceDTO].self, from: data) else { return [:] }

        var result: [String: URL] = [:]
        for (name, entry) in decoded {
            if let location = entry.installLocation, !location.isEmpty { result[name] = URL(fileURLWithPath: location) }
        }
        return result
    }

    private static func resolvePluginDir(
        key: String, installPaths: [String: URL], marketplaces: [String: URL], fileManager: FileManager
    ) -> URL? {
        if let dir = installPaths[key] { return dir }
        // Fallback: "<plugin>@<marketplace>" → marketplace location + plugin subdir.
        let parts = key.split(separator: "@", maxSplits: 1)
        guard parts.count == 2, let mpDir = marketplaces[String(parts[1])] else { return nil }
        let plugin = String(parts[0])
        for candidate in [mpDir.appendingPathComponent("plugins/\(plugin)"), mpDir.appendingPathComponent(plugin)] {
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue { return candidate }
        }
        return nil
    }

    // MARK: - Manifest DTOs

    private nonisolated struct InstalledPluginsDTO: Decodable {
        let plugins: [String: [Record]]?
        nonisolated struct Record: Decodable { let installPath: String? }
    }

    private nonisolated struct MarketplaceDTO: Decodable {
        let installLocation: String?
    }

    // MARK: - Helpers

    private static func namespacedName(_ relPath: String, ext: String) -> String {
        var s = relPath
        if s.lowercased().hasSuffix(ext.lowercased()) { s = String(s.dropLast(ext.count)) }
        return s.replacingOccurrences(of: "/", with: ":")
    }

    /// The leaf directory name of a `.../SKILL.md` relPath — the skill's default
    /// name when it has no frontmatter `name` (e.g. `cat/name/SKILL.md` → `name`).
    private static func leafDirName(_ relPath: String) -> String {
        let dir = relPath.hasSuffix("/SKILL.md") ? String(relPath.dropLast("/SKILL.md".count)) : relPath
        return dir.split(separator: "/").last.map(String.init) ?? dir
    }

    /// Reads the leading `probeBytes` as tolerant UTF-8 (drops up to 3 trailing
    /// bytes cut mid-character). Returns nil for a binary or empty file.
    private static func probeText(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        let prefix = (try? handle.read(upToCount: probeBytes)) ?? Data()
        try? handle.close()
        var slice = prefix
        for _ in 0...3 {
            if let s = String(data: slice, encoding: .utf8) {
                return s.isEmpty ? nil : s
            }
            guard !slice.isEmpty else { return nil }
            slice = slice.dropLast()
        }
        return nil
    }
}
