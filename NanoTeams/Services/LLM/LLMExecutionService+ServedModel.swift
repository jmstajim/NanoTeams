import Foundation

/// What a server that CHOOSES its own model (`LLMProvider.modelChosenByServer`) means for this
/// service: resolving the currently served model before a step pins a tool-calling mode, and the
/// per-model memos that a change of served model makes stale.
extension LLMExecutionService {

    /// Outcome of asking a server-chosen provider what model it currently serves.
    nonisolated enum ServedModelResolution: Equatable, Sendable {
        /// Ready to run with this config (`modelName` updated to the served model when needed,
        /// kept when already matching its own name or an alias, or unchanged on `.unknown`).
        case resolved(LLMConfig)
        /// A 2xx on the listing route that is not this provider's own listing — another server
        /// answering on the address.
        case foreignServer(String)
    }

    // MARK: - Resolving the served model

    /// Resolves `config.modelName` against what a server that chooses its own model currently
    /// serves — before a step resolves and pins a tool-calling mode.
    ///
    /// - `.served(model)`: notes the listing (`noteServedModel`, invalidating stale memos when the
    ///   model or context window changed), notifies `onServedModelObserved` so persisted settings
    ///   follow without waiting for the next poll, and keeps `config.modelName` when `model`
    ///   already answers to it (own name or alias, exact bytes) or adopts `model.suggestedName`
    ///   otherwise (blank, stale, or whitespace-padded).
    /// - `.foreignServer`: returns `.foreignServer(notThisServerMessage)` — LM Studio and Ollama
    ///   serve the same listing and chat routes, so a request sent anyway would run on them under
    ///   this provider's name.
    /// - `.unknown`: returns `.resolved(config)` unchanged. An unreadable listing is often a
    ///   transient (weights restoring, timeout), so the request proceeds and the server's own
    ///   response decides (`404 model_not_found` maps to non-retryable `.modelNotServed`, and a
    ///   blank name is refused by `SplashClient.prepareServer` when the listing stays unreadable).
    func resolveServedModel(
        config: LLMConfig,
        client: (any LLMClient)? = nil
    ) async -> ServedModelResolution {
        guard config.provider.modelChosenByServer else { return .resolved(config) }
        let reading = await (client ?? clientFactory()).servedModel(config: config)
        switch reading {
        case .served(let model):
            noteServedModel(model, baseURLString: config.baseURLString)
            onServedModelObserved?(model, config.baseURLString, config.provider)
            var resolved = config
            resolved.modelName = model.resolvedModelName(for: config.modelName)
            return .resolved(resolved)
        case .foreignServer:
            return .foreignServer(
                config.provider.notThisServerMessage(baseURL: config.baseURLString))
        case .unknown:
            return .resolved(config)
        }
    }

    /// Throwing wrapper around `resolveServedModel(config:client:)` for callers already inside a
    /// throwing `do/catch` seam (consultations, team generation).
    func resolvingServedModel(
        _ config: LLMConfig,
        client: (any LLMClient)? = nil
    ) async throws -> LLMConfig {
        switch await resolveServedModel(config: config, client: client) {
        case .resolved(let resolved):
            return resolved
        case .foreignServer(let message):
            throw LLMClientError.providerError(message)
        }
    }

    // MARK: - A change of served model

    /// Records that the server at `baseURLString` serves `served` — read by the status monitor
    /// (`LLMStatusMonitor.onServedModelChange`) or by a step's own resolution (`resolveServedModel`).
    /// The SAME reading again is a no-op: the two readers report one server, and the second must
    /// not throw away what was probed since the first. A DIFFERENT one (another model, or the
    /// same name with another window — a restart, the only way Splash changes either) forgets
    /// everything this service memoized about a model ON THAT SERVER — the context windows, the
    /// tool-calling answers, the vision verdicts — because the restarted server may serve another
    /// window or capability for the same name. Then the window, tool-calling support, and vision
    /// capability the listing states are written for every name the model answers to, so callers
    /// (`warnIfContextBudgetExceeded`, the fill indicator, `resolveToolCallingMode`,
    /// `mainModelSeesImages`) read the listing's figures instead of asking the server a second time.
    ///
    /// Forgetting is never wrong, only a re-probe: every reader of these memos falls back to its
    /// own probe on a miss. A step already running keeps the mode it pinned at entry.
    func noteServedModel(_ served: ServedModel, baseURLString: String) {
        let server = baseURLString.normalizedBaseURL
        guard notedServedModels[server] != served else { return }
        notedServedModels[server] = served
        let prefix = "\(server)|"
        probedContextLengths = probedContextLengths.filter { !$0.key.hasPrefix(prefix) }
        probedToolCallingSupport = probedToolCallingSupport.filter { !$0.key.hasPrefix(prefix) }
        mainModelVisionCache = mainModelVisionCache.filter { !$0.key.hasPrefix(prefix) }
        for name in served.names {
            // Every server-chosen listing (Splash) vouches for native tool calling on the model
            // it serves, so pre-populating avoids a redundant `/v1/models` round-trip right after
            // `resolveServedModel`.
            probedToolCallingSupport[prefix + name] = true
            if let context = served.contextLength {
                probedContextLengths[prefix + name] = context
            }
            if let vision = served.vision {
                mainModelVisionCache[prefix + name] = vision
            }
        }
    }
}
