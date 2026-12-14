import Foundation

/// Polls the configured LLM server on a background interval and exposes reachability
/// as observable state. Injected into the environment from the app entry point so
/// polling lifecycle is independent of view rendering.
///
/// Three ways in besides the poll loop:
/// - `checkNow()` — an out-of-band probe fired by an explicit user gesture (opening
///   the status-bar model picker). Without it the pill is up to `interval` stale,
///   which is exactly the window a user stares at after starting their server.
/// - `noteReachable()` — one-way positive evidence from a caller that reached the
///   same endpoint by another route (a successful model-list fetch). See
///   `ModelCatalog.refresh`'s return value for why that is proof.
/// - `noteProbeOutcome(reachable:)` — both directions of a foreign probe's verdict
///   (Test Connection): positive is accepted directly, negative triggers a
///   self-probe so the pill can turn red without waiting out the poll interval.
/// - `noteServed(_:baseURL:provider:)` — the served model that probe read, for the polled
///   endpoint only.
///
/// The probe's 2xx body is read once more, for a server that CHOOSES its model (Splash): what it
/// serves — every name, and its context — is published as `servedReport`, the single in-memory
/// statement of it. A CHANGE of it between two polls is handed to `onServedModelChange`, which the
/// app wires to auto-select the served model and invalidate caches keyed by a model on that server
/// (`AppDependencyWiring.servedModelChangeHandler`). Published only when it changes, like every
/// other property here that a view reads.
@Observable @MainActor
final class LLMStatusMonitor {
    /// How long a server may take to answer and still count as reachable. Named
    /// rather than inlined because reachability is ONE bit written by two kinds of
    /// evidence — this probe, and `noteReachable()` from callers whose own request
    /// used a different (looser) timeout. The asymmetry is deliberate and one-way:
    /// a slower answer can only turn the pill green, never red.
    nonisolated static let probeTimeout: TimeInterval = 2.0

    nonisolated struct Endpoint: Hashable {
        let baseURL: String
        let provider: LLMProvider

        init(_ pair: (baseURL: String, provider: LLMProvider)) {
            self.baseURL = pair.baseURL
            self.provider = pair.provider
        }

        /// Whether this is the server `baseURL` names under `provider` — the URL compared in
        /// its normalized form, so a trailing slash or a host's casing is one server.
        func names(baseURL other: String, provider otherProvider: LLMProvider) -> Bool {
            provider == otherProvider && baseURL.normalizedBaseURL == other.normalizedBaseURL
        }

        /// The identity a server's served model is remembered under between polls.
        fileprivate var serverKey: String { "\(provider.rawValue)|\(baseURL.normalizedBaseURL)" }
    }

    /// What the polled server says it serves, and which server said it.
    nonisolated struct ServedModelReport: Equatable {
        let endpoint: Endpoint
        let model: ServedModel
    }

    /// A served model that differs from what the same server said before — or the first thing it
    /// said (`previous == nil`).
    nonisolated struct ServedModelChange: Equatable {
        let endpoint: Endpoint
        let previous: ServedModel?
        let current: ServedModel
    }

    private(set) var isReachable: Bool = false
    private(set) var lastCheckedAt: Date?
    /// A probe is in flight. Rendered only where the user just asked for a check
    /// (the model picker's popover) — never on the pill, which would otherwise
    /// blink for up to 2 s every `interval` for a check nobody requested.
    private(set) var isChecking: Bool = false
    /// What the polled server serves, when it CHOOSES its model and its last probe answered with
    /// its own listing. `nil` — never a guess — for a provider whose request names the model, a
    /// server that did not answer, and before the first probe: no surface may conclude anything
    /// from its absence. Assigned only when it changes.
    private(set) var servedReport: ServedModelReport?

    /// Receives every non-nil served-model reading (`ServedModelReport`), including repeats of
    /// what the same server answered earlier. Wired by the app to keep persisted settings slots
    /// aligned after a round-trip provider switch (e.g. Splash → LM Studio → Splash with no
    /// window open).
    @ObservationIgnored var onServedModelRead: (@MainActor (ServedModelReport) -> Void)?
    /// Receives every change of a server's served model (see `ServedModelChange`). Wired once by
    /// the app; never called with an unchanged model, and never for a probe that did not answer.
    @ObservationIgnored var onServedModelChange: (@MainActor (ServedModelChange) -> Void)?
    /// The last model each server was read to serve, kept across polls of OTHER servers so that
    /// switching the global address away and back still compares like with like. Keyed by
    /// `Endpoint.serverKey`.
    @ObservationIgnored private var lastServedByServer: [String: ServedModel] = [:]

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var probeTask: Task<Bool, Never>?
    /// The endpoint the in-flight probe is measuring. Coalescing is only sound
    /// against the SAME endpoint: a provider flip rewrites URL + model with no Test
    /// Connection, so a caller arriving inside the ≤2 s probe window would otherwise
    /// inherit a verdict about the server it just navigated away from — and, in the
    /// direction that does not self-heal, publish `true` for a host never contacted.
    @ObservationIgnored private var probeEndpoint: Endpoint?
    /// The endpoint that produced `lastCheckedAt`, so callers honoring a freshness window
    /// (`AppDependencyWiring.llmReachabilityProvider`) re-probe immediately after a provider or
    /// URL change instead of reusing another server's verdict (and leaving a newly selected Splash
    /// slot blank for up to 30 s).
    @ObservationIgnored private var lastCheckedEndpoint: Endpoint?
    /// Bumped on every probe start AND in `stopMonitoring`. See the identity guard
    /// in `checkNow`.
    @ObservationIgnored private var probeGeneration = 0
    @ObservationIgnored private var endpointProvider:
        (@MainActor () -> (baseURL: String, provider: LLMProvider))?
    @ObservationIgnored private let session: any NetworkSession

    /// `session` is the house DIP-for-NetworkSession seam that `LLMConnectionChecker`
    /// already accepts, so tests drive real probe classification rather than stubbing
    /// the checker out from under it.
    init(session: any NetworkSession = URLSession.shared) {
        self.session = session
    }

    /// Starts a background polling loop. `endpointProvider` is a closure so the monitor
    /// picks up live configuration changes (URL AND provider) without restart. Runs on
    /// the main actor so the provider can read `@MainActor`-isolated state directly.
    func startMonitoring(
        endpointProvider: @escaping @MainActor () -> (baseURL: String, provider: LLMProvider),
        interval: TimeInterval = 120
    ) {
        stopMonitoring()
        self.endpointProvider = endpointProvider
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // The loop does NOT probe directly: it goes through the same
                // primitive as the manual path, so there is exactly one in-flight
                // slot and exactly one writer of `isReachable`. Opening the picker
                // during a loop tick therefore costs zero extra requests and cannot
                // publish out of order.
                _ = await self.checkNow()
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    /// Probes now, out of band with the poll loop. Coalesces onto any probe already
    /// in flight, so re-opening the picker cannot fan out into N requests.
    ///
    /// Deliberately does NOT restart the poll loop: restarting would re-phase the
    /// interval on every picker open, so a user who touches the picker more often
    /// than `interval` would never get a background poll again.
    @discardableResult
    func checkNow() async -> Bool {
        // No endpoint installed (never wired, or stopped) — nothing to probe.
        guard let endpointProvider else { return isReachable }
        let endpoint = Endpoint(endpointProvider())

        // Coalesce only against a probe measuring the SAME endpoint. Inheriting a
        // verdict about a different server is worse than paying for a second probe.
        if let inFlight = probeTask, probeEndpoint == endpoint { return await inFlight.value }
        // A probe for a stale endpoint can no longer speak for us: cancel it and
        // bump the generation so it cannot publish or clear the new slot.
        if probeTask != nil {
            probeTask?.cancel()
            probeTask = nil
            probeGeneration &+= 1
        }

        probeGeneration &+= 1
        let generation = probeGeneration
        let session = self.session
        // Set on the CALLER's frame, before any suspension, so two `checkNow()`
        // calls in one synchronous frame cannot both start a probe.
        isChecking = true

        let task = Task { @MainActor [weak self] () -> Bool in
            let outcome = await LLMConnectionChecker.probeOutcome(
                baseURL: endpoint.baseURL,
                provider: endpoint.provider,
                timeout: Self.probeTimeout,
                session: session
            )
            let served: ServedModel?
            let reachable: Bool
            if case .http(_, let model) = outcome {
                reachable = true
                served = model
            } else {
                reachable = false
                served = nil
            }
            guard let self else { return reachable }

            // IDENTITY GUARD. A probe cancelled by `stopMonitoring` / `startMonitoring`
            // resumes fast (URLError.cancelled), possibly AFTER a newer probe has taken
            // the slot. Clearing `probeTask` unconditionally would nil the LIVE handle,
            // and the next `checkNow()` would start a second concurrent probe — breaking
            // the single-slot invariant this method exists to hold.
            if self.probeGeneration == generation {
                self.probeTask = nil
                self.probeEndpoint = nil
                self.isChecking = false
            }
            // Honour a stop that landed mid-probe: never publish after teardown.
            guard !Task.isCancelled else { return reachable }
            self.publish(reachable, for: endpoint)
            self.publishServed(served, by: endpoint)
            return reachable
        }
        // Safe: we are on MainActor and the body is @MainActor, so the body cannot
        // start until this frame suspends at the `await` below.
        probeTask = task
        probeEndpoint = endpoint
        return await task.value
    }

    /// Positive-only evidence from a caller that reached the same endpoint another
    /// way. One-way by construction: a failed fetch proves nothing (401 = reachable
    /// but unauthorized; a decode error = reachable but mismatched), so only a probe
    /// can ever turn the pill red.
    func noteReachable() {
        publish(true, for: endpointProvider.map { Endpoint($0()) })
    }

    /// True when the configured endpoint has changed since `lastCheckedAt` was recorded
    /// (compared via `Endpoint.names`, so trailing slashes and host casing are one server).
    var hasStaleEndpoint: Bool {
        guard let endpointProvider, let lastCheckedEndpoint else { return false }
        return !Endpoint(endpointProvider()).names(
            baseURL: lastCheckedEndpoint.baseURL,
            provider: lastCheckedEndpoint.provider)
    }

    /// Evidence from a foreign probe (Test Connection). Positive evidence is
    /// accepted directly — the same 2xx-from-the-same-path argument as
    /// `noteReachable`. Negative evidence is NOT trusted: the foreign probe's
    /// bearer token may differ from the token the monitor resolves from Keychain,
    /// so a failure there is evidence, not a verdict — it triggers an
    /// authoritative self-probe (`checkNow`, own credentials), which CAN turn the
    /// pill red. `publish(false)` therefore still has exactly one writer.
    func noteProbeOutcome(reachable: Bool) async {
        if reachable {
            noteReachable()
        } else {
            _ = await checkNow()
        }
    }

    /// What a foreign probe of the POLLED endpoint read about the model its server chose (Test
    /// Connection's `ConnectionResult.served`, or a Refresh), published as the monitor's own probe
    /// would publish it — so the change hook and auto-selection follow a restart the person just
    /// tested, rather than waiting out the poll interval.
    /// Ignored for any other endpoint: the monitor states what ITS server serves. A 2xx body is
    /// the server's own statement whichever bearer fetched it, so, unlike reachability, a reading
    /// needs no self-probe to be trusted.
    func noteServed(_ served: ServedModel?, baseURL: String, provider: LLMProvider) {
        guard let endpointProvider else { return }
        let endpoint = Endpoint(endpointProvider())
        guard endpoint.names(baseURL: baseURL, provider: provider) else { return }
        publishServed(served, by: endpoint)
    }

    func stopMonitoring() {
        pollTask?.cancel()
        pollTask = nil
        probeTask?.cancel()
        probeTask = nil
        probeEndpoint = nil
        // Invalidate any probe still resuming, so its identity guard fails and it
        // cannot clear a future slot or a future `isChecking`.
        probeGeneration &+= 1
        // The canceller owns the flag: the cancelled probe's guard returns without
        // clearing it, so without this a stop mid-probe strands `isChecking == true`
        // and the picker shows "Checking server…" forever.
        isChecking = false
        endpointProvider = nil
        // Nothing is being polled, so nothing is known to be served. The memory of what each
        // server served is kept: it is what a later change is compared against.
        if servedReport != nil { servedReport = nil }
    }

    /// What `endpoint`'s server serves, when the monitor's last probe was of that server and it
    /// said. `nil` for any other server: the monitor polls one endpoint, and absence of data about
    /// another is not a statement about it.
    func servedModel(baseURL: String, provider: LLMProvider) -> ServedModel? {
        guard let servedReport, servedReport.endpoint.names(baseURL: baseURL, provider: provider)
        else { return nil }
        return servedReport.model
    }

    /// Publishes what the probe read, only when it differs, and hands a CHANGE of a server's
    /// model to `onServedModelChange`. A probe that read nothing clears the published value (a
    /// silent server says nothing about what it serves) but not the memory a later change is
    /// compared against — a restart with another model is exactly a poll that read nothing
    /// between two that read different things.
    private func publishServed(_ served: ServedModel?, by endpoint: Endpoint) {
        let report = served.map { ServedModelReport(endpoint: endpoint, model: $0) }
        if report != servedReport { servedReport = report }
        guard let served, let report else { return }
        onServedModelRead?(report)
        let previous = lastServedByServer[endpoint.serverKey]
        guard previous != served else { return }
        lastServedByServer[endpoint.serverKey] = served
        onServedModelChange?(ServedModelChange(endpoint: endpoint, previous: previous, current: served))
    }

    private func publish(_ reachable: Bool, for endpoint: Endpoint?) {
        isReachable = reachable
        // Elapsed-time marker for display, not an ordering source — `Date()` is the
        // right clock here (and is what this property has always carried).
        lastCheckedAt = Date()
        lastCheckedEndpoint = endpoint
    }

    nonisolated deinit {
        pollTask?.cancel()
        probeTask?.cancel()
    }
}
