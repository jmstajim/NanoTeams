import Foundation

/// What a server that CHOOSES its own model (`LLMProvider.modelChosenByServer`) means for this
/// service: the check a step makes before it pins a tool-calling mode, and the per-model memos
/// that a change of served model makes stale.
extension LLMExecutionService {

    // MARK: - The step's check

    /// The refusal a request on `config` would meet on a server that chooses its model — or
    /// `nil`: when the server serves the name (as its own or an alias), when the provider's
    /// request names the model rather than the server choosing it, and when nothing was learned.
    /// Another server answering on the address IS a refusal (`ServedModelRefusal.foreignServer`):
    /// LM Studio and Ollama serve the same listing route and the same chat route, so a request
    /// sent anyway would run on them under this provider's name.
    ///
    /// The `nil` for "nothing was learned" is a decision, not a gap. An unreadable listing is a
    /// transient as often as not (the server restoring released weights, a timeout), and
    /// `.modelNotServed` is never retried — failing on it would turn a hiccup on
    /// `GET /v1/models` into a permanent step failure claiming a mismatch nobody observed. The
    /// request goes instead, and the server judges it: a name it does not serve comes back
    /// `404 model_not_found`, which its client reads as the same `.modelNotServed` (with the
    /// served list re-read, or `nil`), and the step fails after that one attempt.
    ///
    /// A listing read here is also NOTED (`noteServedModel`): this is the one reader that sees
    /// every such server a step talks to — a role override's or Vision's included, which the
    /// status monitor does not poll — so a restart with another window is read at the step's
    /// entry rather than never.
    func servedModelRefusal(config: LLMConfig, client: any LLMClient) async -> ServedModelRefusal? {
        guard config.provider.modelChosenByServer else { return nil }
        let reading = await client.servedModel(config: config)
        if let model = reading.model {
            noteServedModel(model, baseURLString: config.baseURLString)
        }
        return reading.refusal(for: config)
    }

    // MARK: - A change of served model

    /// Records that the server at `baseURLString` serves `served` — read by the status monitor
    /// (`LLMStatusMonitor.onServedModelChange`) or by a step's own check (`servedModelRefusal`).
    /// The SAME reading again is a no-op: the two readers report one server, and the second must
    /// not throw away what was probed since the first. A DIFFERENT one (another model, or the
    /// same name with another window — a restart, the only way Splash changes either) forgets
    /// everything this service memoized about a model ON THAT SERVER — the context windows, the
    /// tool-calling answers, the vision verdicts — because the restarted server may serve another
    /// window or capability for the same name. Then the window the listing states is written for
    /// every name the model answers to, so the budget surfaces (`warnIfContextBudgetExceeded`,
    /// the fill indicator) read the listing's figure instead of asking the server a second time.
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
        guard let context = served.contextLength else { return }
        for name in served.names {
            probedContextLengths[prefix + name] = context
        }
    }
}
