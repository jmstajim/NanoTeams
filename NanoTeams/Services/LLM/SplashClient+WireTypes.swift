import Foundation

/// The two Splash responses the model surface reads, each cut down to the members something
/// reads. Lenient throughout: a member of a type this build did not expect costs that member,
/// never the response (Splash 1.7.4 is the only build read; later ones may reshape telemetry).
nonisolated extension SplashClient {

    /// `owned_by` on every entry of Splash's `/v1/models` (`server.py`, 1.7.4) — what tells its
    /// listing from the same route on LM Studio or Ollama.
    static let ownerName = "splash"

    // MARK: - GET /v1/models

    /// The served model and its aliases: one model, several names.
    struct ModelsResponse: Decodable {
        var data: [Entry]

        struct Entry: Decodable, Equatable {
            var id: String
            var ownedBy: String?
            /// Present on an ALIAS (`--served-model-name`), naming the model it stands for.
            /// Absent on the one entry that is the model's own name.
            var root: String?
            var contextLength: Int?
            var maxModelLen: Int?
            var vision: Bool?
            /// `reasoning.efforts` — the efforts this model's template accepts by name. Empty
            /// for a model that only has thinking on or off.
            var reasoningEfforts: [String]

            enum CodingKeys: String, CodingKey {
                case id, root, vision, reasoning
                case ownedBy = "owned_by"
                case contextLength = "context_length"
                case maxModelLen = "max_model_len"
            }

            enum ReasoningKeys: String, CodingKey { case efforts }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                id = try c.decode(String.self, forKey: .id)
                ownedBy = (try? c.decodeIfPresent(String.self, forKey: .ownedBy)) ?? nil
                root = (try? c.decodeIfPresent(String.self, forKey: .root)) ?? nil
                contextLength = (try? c.decodeIfPresent(Int.self, forKey: .contextLength)) ?? nil
                maxModelLen = (try? c.decodeIfPresent(Int.self, forKey: .maxModelLen)) ?? nil
                vision = (try? c.decodeIfPresent(Bool.self, forKey: .vision)) ?? nil
                if let reasoning = try? c.nestedContainer(keyedBy: ReasoningKeys.self, forKey: .reasoning) {
                    reasoningEfforts = ((try? reasoning.decodeIfPresent([String].self, forKey: .efforts)) ?? nil) ?? []
                } else {
                    reasoningEfforts = []
                }
            }

            /// The context this server serves the model with. `context_length` and
            /// `max_model_len` are two spellings of one number (both are sent, equal); the
            /// second is the fallback for a build that sends only it. Never zero.
            var servedContextLength: Int? {
                [contextLength, maxModelLen].compactMap { $0 }.first { $0 > 0 }
            }
        }

        /// The names in the order the picker should offer them: the model's own name first,
        /// then its aliases.
        var servedNames: [String] {
            var own: [String] = []
            var aliases: [String] = []
            for entry in data {
                if entry.root == nil { own.append(entry.id) } else { aliases.append(entry.id) }
            }
            return own + aliases
        }

        /// The entry a configured name resolves to — itself, or the alias carrying that name.
        func entry(named name: String) -> Entry? {
            data.first { $0.id == name }
        }

        /// The model's own entry (`root == nil`), falling back to the first entry when the listing
        /// carries only aliases.
        var primaryEntry: Entry? {
            data.first { $0.root == nil } ?? data.first
        }

        /// The entry matching `name`, or `primaryEntry` when `name` is blank or stale. Splash
        /// serves one model per process, so capability queries against a live server describe that
        /// served model rather than returning `nil` before a slot has adopted the new name.
        func servedOrPrimaryEntry(named name: String) -> Entry? {
            entry(named: name) ?? primaryEntry
        }

        /// The listing as the one model it describes: every name, the context window and the
        /// vision flag the model's own entry states (an alias's entry states the same facts, and
        /// is the fallback for a listing that carries only aliases). `nil` for a listing with no
        /// entries.
        var servedModel: ServedModel? {
            let own = data.first { $0.root == nil }
            let context = own?.servedContextLength ?? data.lazy.compactMap(\.servedContextLength).first
            let vision = own?.vision ?? data.lazy.compactMap(\.vision).first
            return ServedModel(names: servedNames, contextLength: context, vision: vision)
        }
    }

    /// Decodes a `/v1/models` body and accepts it only as SPLASH's: at least one entry, every
    /// entry owned by `splash`. `nil` for anything else — another server's listing on the same
    /// route, a proxy's page, an empty list (Splash always serves exactly one model).
    static func splashListing(from data: Data) -> ModelsResponse? {
        guard let listing = try? JSONCoderFactory.makeWireDecoder().decode(ModelsResponse.self, from: data),
              !listing.data.isEmpty,
              listing.data.allSatisfy({ $0.ownedBy == ownerName })
        else { return nil }
        return listing
    }

    // MARK: - GET /status

    /// The server's own account of itself. Needs the API key when one is set, unlike `/health`.
    struct StatusResponse: Decodable {
        /// `weights.released` — the weights were freed after an idle period; the next request
        /// restores them before it answers.
        var weightsReleased: Bool?
        /// `weights.restoring` — that restore is under way.
        var weightsRestoring: Bool?
        /// `instance.id` — one per server process.
        var instanceID: String?
        /// `identity.cache.build_id` — the build the server's cache identity is keyed on.
        var cacheBuildID: String?
        /// `memory_plan.budget.concurrent_requests` — how many requests it decodes at once.
        var concurrentRequests: Int?

        enum CodingKeys: String, CodingKey {
            case weights, instance, identity
            case memoryPlan = "memory_plan"
        }
        enum WeightsKeys: String, CodingKey { case released, restoring }
        enum InstanceKeys: String, CodingKey { case id }
        enum IdentityKeys: String, CodingKey { case cache }
        enum CacheKeys: String, CodingKey { case buildID = "build_id" }
        enum PlanKeys: String, CodingKey { case budget }
        enum BudgetKeys: String, CodingKey { case concurrentRequests = "concurrent_requests" }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let weights = try? c.nestedContainer(keyedBy: WeightsKeys.self, forKey: .weights) {
                weightsReleased = (try? weights.decodeIfPresent(Bool.self, forKey: .released)) ?? nil
                weightsRestoring = (try? weights.decodeIfPresent(Bool.self, forKey: .restoring)) ?? nil
            }
            if let instance = try? c.nestedContainer(keyedBy: InstanceKeys.self, forKey: .instance) {
                instanceID = (try? instance.decodeIfPresent(String.self, forKey: .id)) ?? nil
            }
            if let identity = try? c.nestedContainer(keyedBy: IdentityKeys.self, forKey: .identity),
               let cache = try? identity.nestedContainer(keyedBy: CacheKeys.self, forKey: .cache) {
                cacheBuildID = (try? cache.decodeIfPresent(String.self, forKey: .buildID)) ?? nil
            }
            if let plan = try? c.nestedContainer(keyedBy: PlanKeys.self, forKey: .memoryPlan),
               let budget = try? plan.nestedContainer(keyedBy: BudgetKeys.self, forKey: .budget) {
                concurrentRequests = (try? budget.decodeIfPresent(Int.self, forKey: .concurrentRequests)) ?? nil
            }
        }

        /// Whether the weights are resident. The server's own definition of "released"
        /// (`server.py`): freed and not on their way back. `nil` when `/status` did not say.
        var weightsAreResident: Bool? {
            guard let weightsReleased else { return nil }
            return !(weightsReleased && weightsRestoring != true)
        }
    }
}
