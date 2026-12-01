import Foundation

@testable import NanoTeams

/// How NanoTeams 2.0.0 — the published release, tree `52e4397a` — reads and rewrites the stored
/// settings that name an LLM provider, modelled from its source so a test can "open 2.0.0"
/// between two launches of this build (DEBTS Q-20).
///
/// Small and pure on purpose: each member models ONE read or ONE rewrite 2.0.0 performs, and its
/// doc comment cites the lines of `git show 52e4397a:<file>` it was built from. 2.0.0 is frozen,
/// so nothing here may follow this build: a change to this file is a change to the model of a
/// released binary and must cite the line that proves it.
nonisolated enum Release200 {

    // MARK: - Providers

    /// The providers 2.0.0 decodes — `52e4397a:NanoTeams/Services/LLM/LLMTypes.swift:5-7`, with
    /// the defaults of `:25-26` (`defaultBaseURL`) and `:32-33` (`defaultModel`).
    enum Provider: String, CaseIterable {
        case lmStudio, ollama

        var defaultBaseURL: String {
            switch self {
            case .lmStudio: "http://127.0.0.1:1234"
            case .ollama: "http://127.0.0.1:11434"
            }
        }

        var defaultModel: String {
            switch self {
            case .lmStudio: "openai/gpt-oss-20b"
            case .ollama: "gpt-oss:20b"
            }
        }
    }

    // MARK: - Keys

    /// `52e4397a:NanoTeams/Services/Store/StoreConfiguration+Keys.swift:9` and
    /// `NanoTeams/Domain/Constants/UserDefaultsKeys.swift:8-9, 20, 26, 44-47, 74, 111, 121, 123`.
    /// Spelled out, not read from this build's constants: these are 2.0.0's names.
    enum Key {
        static let llmProvider = "llmProvider"
        static let llmBaseURL = "NanoTeams.llm.baseURL.v1"
        static let llmModel = "NanoTeams.llm.model.v1"
        static let providerEndpoints = "NanoTeams.llm.providerEndpoints.v1"
        static let visionModelName = "NanoTeams.vision.model.v1"
        static let visionBaseURL = "NanoTeams.vision.baseURL.v1"
        static let visionProvider = "NanoTeams.vision.provider.v1"
        static let benchmarkTarget = "NanoTeams.benchmark.target.v1"
        static let benchmarkExcludedProviders = "NanoTeams.benchmark.excludedProviders.v1"
        static let teamGenLLMOverride = "NanoTeams.teamgen.llmOverride.v1"
        static let bashJudgeLLMOverride = "NanoTeams.bash.judgeLLMOverride.v1"
        static let computerUseJudgeLLMOverride = "NanoTeams.computerUse.judgeLLMOverride.v1"
        static let mcpJudgeLLMOverride = "NanoTeams.mcp.judgeLLMOverride.v1"
    }

    // MARK: - The global slot

    struct GlobalSlot: Equatable {
        var provider: Provider
        var baseURL: String
        var model: String
    }

    /// `StoreConfiguration.swift:1083-1087`: an unknown provider falls back to LM Studio and KEEPS
    /// the stored address and model — the mixing Q-20 names.
    static func globalSlot(in storage: ConfigurationStorage) -> GlobalSlot {
        let provider = storage.string(forKey: Key.llmProvider).flatMap(Provider.init(rawValue:)) ?? .lmStudio
        return GlobalSlot(
            provider: provider,
            baseURL: storage.string(forKey: Key.llmBaseURL) ?? provider.defaultBaseURL,
            model: storage.string(forKey: Key.llmModel) ?? provider.defaultModel)
    }

    /// A provider pick in 2.0.0's Settings → LLM — `StoreConfiguration.swift:71-93`: writes the
    /// provider key, remembers the outgoing endpoint in the shared memory dictionary (decoded
    /// WHOLE at `:1080-1082` as `[String: ProviderEndpoint]` and re-encoded whole at `:125-130`,
    /// so an entry under a provider 2.0.0 does not know survives), restores the incoming one or
    /// its defaults (`:86-87`, blank → default), and writes both keys through their `didSet`s.
    static func pickProvider(_ provider: Provider, in storage: ConfigurationStorage) {
        let current = globalSlot(in: storage)
        storage.set(provider.rawValue, forKey: Key.llmProvider)
        guard current.provider != provider else { return }
        var memory = storage.data(forKey: Key.providerEndpoints)
            .flatMap { try? JSONDecoder().decode([String: StoreConfiguration.ProviderEndpoint].self, from: $0) }
            ?? [:]
        memory[current.provider.rawValue] = .init(url: current.baseURL, model: current.model)
        storage.set(try? JSONEncoder().encode(memory), forKey: Key.providerEndpoints)
        let restored = memory[provider.rawValue]
        storage.set(nonBlank(restored?.url) ?? provider.defaultBaseURL, forKey: Key.llmBaseURL)
        storage.set(nonBlank(restored?.model) ?? provider.defaultModel, forKey: Key.llmModel)
    }

    /// A model pick — `StoreConfiguration.swift:174-176`: writes its own key only.
    static func pickModel(_ model: String, in storage: ConfigurationStorage) {
        storage.set(model, forKey: Key.llmModel)
    }

    // MARK: - The Vision slot

    struct VisionSlot: Equatable {
        /// What Vision SPEAKS: its own provider, else the global one
        /// (`StoreConfiguration+ModelResolution.swift:38-40`).
        var speaks: Provider
        /// Where it sends: its own address, else the global one (`:28-32`).
        var sendsTo: String
    }

    /// `StoreConfiguration.swift:1117-1120`: an unknown Vision provider decodes as `nil` — inherit
    /// the global one — while the stored address is kept.
    static func visionSlot(in storage: ConfigurationStorage) -> VisionSlot {
        let own = storage.string(forKey: Key.visionProvider).flatMap(Provider.init(rawValue:))
        let address = (storage.string(forKey: Key.visionBaseURL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let global = globalSlot(in: storage)
        return VisionSlot(
            speaks: own ?? global.provider,
            sendsTo: address.isEmpty ? global.baseURL.trimmingCharacters(in: .whitespacesAndNewlines) : address)
    }

    // MARK: - Overrides

    struct Override: Equatable {
        var baseURLString: String?
        var modelName: String?
        var provider: Provider?
    }

    /// `52e4397a:NanoTeams/Domain/LLMOverride.swift:41-53`: an unknown provider decodes as `nil` —
    /// inherit the global one — and the address and model are kept.
    static func decodeOverride(_ object: [String: Any]) -> Override {
        Override(
            baseURLString: object["baseURLString"] as? String,
            modelName: object["modelName"] as? String,
            provider: (object["provider"] as? String).flatMap(Provider.init(rawValue:)))
    }

    /// A settings override as 2.0.0 loads it — `StoreConfiguration.swift:1143-1148` (team
    /// generation), `:1244-1247` (bash judge), `:1271-1281` (computer-use and MCP judges): decoded,
    /// and kept only when not empty.
    static func settingsOverride(forKey key: String, in storage: ConfigurationStorage) -> Override? {
        guard let data = storage.data(forKey: key),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        let decoded = decodeOverride(object)
        let isEmpty = decoded.baseURLString == nil && decoded.modelName == nil && decoded.provider == nil
        return isEmpty ? nil : decoded
    }

    /// A settings-override edit in 2.0.0 — `StoreConfiguration.swift:544-553` and its twins:
    /// the synthesized encoder of `LLMOverride.swift:10-18` writes the three fields it has.
    static func setSettingsOverride(_ override: Override?, forKey key: String, in storage: ConfigurationStorage) {
        guard let override else { storage.removeObject(forKey: key); return }
        storage.set(try? JSONSerialization.data(withJSONObject: encode(override), options: [.sortedKeys]), forKey: key)
    }

    private static func encode(_ override: Override) -> [String: Any] {
        var object: [String: Any] = [:]
        if let url = override.baseURLString { object["baseURLString"] = url }
        if let model = override.modelName { object["modelName"] = model }
        if let provider = override.provider { object["provider"] = provider.rawValue }
        return object
    }

    // MARK: - teams.json

    /// What 2.0.0's first write of `teams.json` does to the file — any team edit, and the open
    /// that reconciles a newer folder (`NTMSRepository+Bootstrap.swift:264-266`). It decodes every
    /// role's `llmOverride` through `LLMOverride.init(from:)` (`TeamRoleDefinition.swift:205`) and
    /// re-encodes it with the synthesized encoder (`LLMOverride.swift:10-18`): an unknown provider
    /// is dropped and the address and model are kept. Modelled on the JSON so every other byte
    /// passes through; a key this build added to a role or team would be dropped as well, which
    /// is why the scheme adds none.
    static func rewriteTeamsJSON(_ data: Data) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var teams = root["teams"] as? [[String: Any]]
        else { return data }
        for t in teams.indices {
            guard var roles = teams[t]["roles"] as? [[String: Any]] else { continue }
            for r in roles.indices {
                guard let object = roles[r]["llmOverride"] as? [String: Any] else { continue }
                roles[r]["llmOverride"] = encode(decodeOverride(object))
            }
            teams[t]["roles"] = roles
        }
        root["teams"] = teams
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    /// A role's override as 2.0.0 reads it from `teams.json`.
    static func roleOverride(inTeamsJSON data: Data, teamID: String, roleID: String) throws -> Override? {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let teams = root?["teams"] as? [[String: Any]] ?? []
        let role = teams.first { ($0["id"] as? String) == teamID }
            .flatMap { ($0["roles"] as? [[String: Any]])?.first { ($0["id"] as? String) == roleID } }
        return (role?["llmOverride"] as? [String: Any]).map(decodeOverride)
    }

    /// A role-override edit in 2.0.0's role editor, as it lands in `teams.json`.
    static func setRoleOverride(
        _ override: Override?, inTeamsJSON data: Data, teamID: String, roleID: String
    ) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var teams = root["teams"] as? [[String: Any]],
              let t = teams.firstIndex(where: { ($0["id"] as? String) == teamID }),
              var roles = teams[t]["roles"] as? [[String: Any]],
              let r = roles.firstIndex(where: { ($0["id"] as? String) == roleID })
        else { return data }
        roles[r]["llmOverride"] = override.map(encode)
        teams[t]["roles"] = roles
        root["teams"] = teams
        return try rewriteTeamsJSON(JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]))
    }

    // MARK: - The benchmark target

    struct Target: Equatable {
        var provider: Provider
        var baseURLString: String
        var modelName: String
    }

    /// `StoreConfiguration.swift:1096-1097`: `BenchmarkTarget.provider` is not optional
    /// (`52e4397a:NanoTeams/Domain/BenchmarkTarget.swift:13`), so a target on a provider 2.0.0
    /// does not know does not decode — `nil`.
    static func benchmarkTarget(in storage: ConfigurationStorage) -> Target? {
        guard let data = storage.data(forKey: Key.benchmarkTarget),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let provider = (object["provider"] as? String).flatMap(Provider.init(rawValue:)),
              let url = object["baseURLString"] as? String,
              let model = object["modelName"] as? String
        else { return nil }
        return Target(provider: provider, baseURLString: url, modelName: model)
    }

    /// Opening 2.0.0's benchmark screen — `BenchmarkSettingsView.swift:120-121`: a missing (or
    /// undecodable) target is replaced by one seeded from the global slot and persisted through
    /// `StoreConfiguration.swift:419-428`.
    static func openBenchmarkScreen(in storage: ConfigurationStorage) {
        guard benchmarkTarget(in: storage) == nil else { return }
        let global = globalSlot(in: storage)
        let object: [String: Any] = [
            "provider": global.provider.rawValue, "baseURLString": global.baseURL, "modelName": global.model,
        ]
        storage.set(try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), forKey: Key.benchmarkTarget)
    }

    // MARK: - Sweep exclusions

    /// `StoreConfiguration.swift:1098-1100`: values 2.0.0 does not know are dropped on read.
    static func excludedProviders(in storage: ConfigurationStorage) -> Set<Provider> {
        Set((storage.object(forKey: Key.benchmarkExcludedProviders) as? [String] ?? [])
            .compactMap(Provider.init(rawValue:)))
    }

    /// A sweep-row toggle — `StoreConfiguration.swift:442-449`: writes the providers it knows,
    /// sorted, and nothing else.
    static func toggleExclusion(_ provider: Provider, in storage: ConfigurationStorage) {
        var set = excludedProviders(in: storage)
        if set.contains(provider) { set.remove(provider) } else { set.insert(provider) }
        storage.set(set.map(\.rawValue).sorted(), forKey: Key.benchmarkExcludedProviders)
    }

    // MARK: - Benchmark history

    /// The two files 2.0.0 opens — `BenchmarkHistoryStore.swift:39-40`.
    static let historyFiles = ["provenance.jsonl", "results.jsonl"]

    /// `BenchmarkHistoryStore.swift:81-91`, run after every measurement
    /// (`GenerationBenchmarkRunner.swift:224`): decodes the runs, keeps the newest `limit` of
    /// those that DECODE, keeps only their samples, and rewrites both files. A run on a provider
    /// 2.0.0 does not know does not decode, so it — and every sample of it — is gone.
    ///
    /// Decoded here with this build's `GenerationBenchmarkRun`, which differs from 2.0.0's only in
    /// the provider enum (the `GenerationBenchmark.swift` diff over `52e4397a..HEAD` is doc
    /// comments), with 2.0.0's provider set applied on top.
    static func pruneHistory(in directory: URL, limit: Int) throws {
        let decoder = JSONCoderFactory.makeDateDecoder()
        let encoder = JSONCoderFactory.makeJSONLEncoder()
        let runsURL = directory.appendingPathComponent(historyFiles[0])
        let samplesURL = directory.appendingPathComponent(historyFiles[1])
        let runs = lines(at: runsURL).compactMap { line -> GenerationBenchmarkRun? in
            guard let run = try? decoder.decode(GenerationBenchmarkRun.self, from: Data(line.utf8)),
                  Provider(rawValue: run.provider.rawValue) != nil
            else { return nil }
            return run
        }
        guard runs.count > limit else { return }
        let keep = runs.sorted { $0.startedAt < $1.startedAt }.suffix(limit)
        let keepIDs = Set(keep.map(\.id))
        let samples = lines(at: samplesURL)
            .compactMap { try? decoder.decode(GenerationBenchmarkSample.self, from: Data($0.utf8)) }
            .filter { keepIDs.contains($0.runID) }
        try body(of: Array(keep), encoder: encoder).write(to: runsURL, options: .atomic)
        try body(of: samples, encoder: encoder).write(to: samplesURL, options: .atomic)
    }

    /// "Clear history" in 2.0.0 — `BenchmarkHistoryStore.swift:157-179`: removes its two files.
    static func clearHistory(in directory: URL) throws {
        for name in historyFiles {
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }

    // MARK: - Helpers

    private static func nonBlank(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private static func lines(at url: URL) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    private static func body<T: Encodable>(of values: [T], encoder: JSONEncoder) throws -> Data {
        var data = Data()
        for value in values {
            data.append(try encoder.encode(value))
            data.append(0x0A)
        }
        return data
    }
}
