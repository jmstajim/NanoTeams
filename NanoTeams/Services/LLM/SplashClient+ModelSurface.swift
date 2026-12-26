import Foundation

// MARK: - The server's model surface

/// What Splash says about the model it serves, and the one thing it lets a client do to it.
///
/// Two routes answer everything: `GET /v1/models` (the served model and its aliases, with its
/// context, vision and reasoning facts) and `GET /status` (whether the weights are resident).
/// There is no route to load, switch, download or delete a model — the model is chosen where
/// the server is started — so `loadModel` and `fetchEmbeddingModels` keep the protocol's
/// defaults: the first throws, the second lists nothing (Splash has no embeddings route).
nonisolated extension SplashClient {

    private static let probeTimeout: TimeInterval = 5

    // MARK: Requests

    private func get(_ path: [String], baseURLString: String) async throws -> Data {
        try await send(method: "GET", path: path, baseURLString: baseURLString, body: nil)
    }

    private func send(
        method: String, path: [String], baseURLString: String, body: Data?
    ) async throws -> Data {
        guard var url = URL(string: baseURLString) else {
            throw LLMClientError.invalidBaseURL(baseURLString)
        }
        for component in path { url.append(path: component) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = Self.probeTimeout
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.applyLLMServerBearer(baseURL: baseURLString, resolver: tokenResolver)

        let (data, response) = try await session.sessionData(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMClientError.missingResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw SplashErrorMapper.error(
                status: http.statusCode,
                body: String(data: data, encoding: .utf8),
                retryAfterSeconds: http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
        }
        return data
    }

    /// `GET /v1/models`, accepted only as Splash's own listing. Another server answering on
    /// this address — LM Studio and Ollama both serve the same path — is a wrong address or a
    /// wrong provider, and is refused as such rather than read as a model list.
    func listing(baseURLString: String) async throws -> ModelsResponse {
        let data = try await get(["v1", "models"], baseURLString: baseURLString)
        guard let listing = Self.splashListing(from: data) else {
            throw LLMClientError.providerError(
                LLMProvider.splash.notThisServerMessage(baseURL: baseURLString))
        }
        return listing
    }

    private func status(baseURLString: String) async throws -> StatusResponse {
        let data = try await get(["status"], baseURLString: baseURLString)
        return try JSONCoderFactory.makeWireDecoder().decode(StatusResponse.self, from: data)
    }

    // MARK: Models

    /// The model's own name — one entry, always. Its aliases are the same model under other
    /// names; offering them as separate rows would present one model as several.
    ///
    /// Neither `format` nor `quantization` is filled: Splash states neither as a field, and
    /// the tag in an id (`:UD-Q4_K_M`) is the server's label, not something to parse a
    /// quantization out of.
    func fetchModels(config: LLMConfig, visionOnly: Bool) async throws -> [LLMModelInfo] {
        try await listing(baseURLString: config.baseURLString).data
            .filter { $0.root == nil }
            .filter { !visionOnly || $0.vision == true }
            .map { LLMModelInfo(name: $0.id) }
    }

    /// The served model under every name it answers to — or, for a 2xx that is not Splash's own
    /// listing, `.foreignServer`, judged by the same rule as reachability
    /// (`LLMProvider.isOwnReachabilityAnswer`, so the step and Test Connection agree about what
    /// answers at an address). `.unknown` for no answer and for a refusal: a request meets the
    /// same refusal and is judged by it.
    func servedModel(config: LLMConfig) async -> ServedModelReading {
        guard let data = try? await get(["v1", "models"], baseURLString: config.baseURLString)
        else { return .unknown }
        guard LLMProvider.splash.isOwnReachabilityAnswer(data) else { return .foreignServer }
        return Self.splashListing(from: data)?.servedModel.map(ServedModelReading.served) ?? .unknown
    }

    private func servedEntry(config: LLMConfig) async -> ModelsResponse.Entry? {
        (try? await listing(baseURLString: config.baseURLString))?.entry(named: config.modelName)
    }

    private func servedOrPrimaryEntry(config: LLMConfig) async -> ModelsResponse.Entry? {
        (try? await listing(baseURLString: config.baseURLString))?.servedOrPrimaryEntry(named: config.modelName)
    }

    func modelSupportsVision(config: LLMConfig) async -> Bool? {
        guard let response = try? await listing(baseURLString: config.baseURLString) else { return nil }
        return response.entry(named: config.modelName)?.vision ?? response.primaryEntry?.vision
    }

    func modelContextLength(config: LLMConfig) async -> Int? {
        guard let response = try? await listing(baseURLString: config.baseURLString) else { return nil }
        return response.entry(named: config.modelName)?.servedContextLength
            ?? response.primaryEntry?.servedContextLength
    }

    /// `true` when this Splash server answers with a valid listing; `nil` otherwise — unreachable
    /// or not Splash — which resolves to prompt-taught, the fail-closed side. Blank or stale slot
    /// names fall back to the server's primary served entry because Splash serves one model per
    /// process and auto-selects it.
    ///
    /// Splash has no per-model "tools" flag because it has no model without them: a model
    /// installs only as a family whose chat format declares its call syntax
    /// (`ChatFormat.call_syntax`, a required field in `server/chat_format.py`, 1.7.4), and the
    /// server renders `tools` into that family's template and reads the calls back in it. So
    /// "served by this Splash" IS the provider's capability answer — the provider's own
    /// statement about the model, not a table of families kept here (CLAUDE.md #330).
    func toolCallingSupport(config: LLMConfig) async -> Bool? {
        await servedOrPrimaryEntry(config: config) == nil ? nil : true
    }

    func modelLoadDetails(config: LLMConfig) async -> ModelLoadDetails? {
        guard let entry = await servedEntry(config: config) else { return nil }
        let status = try? await status(baseURLString: config.baseURLString)
        var fields: [ModelLoadDetails.Field] = []
        appendStatusField(from: status, to: &fields)
        if let context = entry.servedContextLength {
            fields.append(.init(label: "Context length", value: String(context)))
        }
        if let vision = entry.vision {
            fields.append(.init(label: "Vision", value: vision ? "Yes" : "No"))
        }
        if !entry.reasoningEfforts.isEmpty {
            fields.append(.init(label: "Reasoning efforts", value: entry.reasoningEfforts.joined(separator: ", ")))
        }
        if let concurrent = status?.concurrentRequests, concurrent > 0 {
            fields.append(.init(label: "Concurrent requests", value: String(concurrent)))
        }
        return fields.isEmpty ? nil : ModelLoadDetails(fields: fields)
    }

    private func appendStatusField(
        from status: StatusResponse?, to fields: inout [ModelLoadDetails.Field]
    ) {
        guard let status else { return }
        if status.weightsRestoring == true {
            fields.append(.init(label: "State", value: "Restoring"))
        } else if let resident = status.weightsAreResident {
            fields.append(.init(label: "State", value: resident ? "Loaded" : "Released"))
        }
    }

    // MARK: Residency

    /// The served model when its weights are resident, nothing when they were released — one
    /// instance, under the model's own name, carrying the aliases a slot may name it by (so a
    /// reader can tell an alias from a name this server does not serve).
    ///
    /// `.unsupported` when either route cannot be read — `/status` wants the API key where one
    /// is set, and a build without the `weights` member says nothing — because a listing that
    /// guessed would let the benchmark record "this machine is clear" about a server it never
    /// heard from.
    func listLoadedInstances(
        provider _: LLMProvider, baseURLString: String
    ) async throws -> LoadedInstanceListing {
        guard let status = try? await status(baseURLString: baseURLString),
              let resident = status.weightsAreResident,
              let names = (try? await listing(baseURLString: baseURLString))?.servedNames,
              let name = names.first
        else { return .unsupported }
        return .listed(resident
            ? [LoadedModelInstance(modelName: name, instanceID: name, aliases: Array(names.dropFirst()))]
            : [])
    }

    /// `POST /v1/memory/release` — frees the weights; the next request restores them. The only
    /// eviction Splash offers, and it is the whole server's: `instanceID` names nothing the
    /// route could address. Idempotent (an already-released server answers 200); a server busy
    /// with a request answers `engine_busy`, which is thrown as what it is.
    func unloadModel(
        provider _: LLMProvider, instanceID _: String, baseURLString: String
    ) async throws {
        // The route takes no fields — any field is a 400 — so the body is the empty object.
        _ = try await send(
            method: "POST", path: ["v1", "memory", "release"], baseURLString: baseURLString,
            body: Data("{}".utf8))
    }
}
