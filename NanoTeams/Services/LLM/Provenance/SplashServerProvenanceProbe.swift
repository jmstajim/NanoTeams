import Foundation

/// What a Splash server says about itself, from `GET /status`.
///
/// Splash (1.7.4) has no version route and puts no version in a header — `Server: Splash`,
/// nothing more — so `version` stays nil: the release a server was installed from is not
/// something a client can read, and a guess would be an inference recorded as a measurement.
/// What `/status` does state is recorded under its own name: the build its cache identity is
/// keyed on, and the id of the running process (a restart — which is how the model changes —
/// is a new one). No serving-engine probe: the engine is Splash.
nonisolated struct SplashServerProvenanceProbe: ServerProvenanceProbe {

    /// Row labels, named for what the server calls each value.
    static let cacheBuildLabel = "Splash cache build"
    static let instanceLabel = "Server instance"

    let session: any NetworkSession
    let tokenResolver: any LLMTokenResolver

    init(
        session: any NetworkSession = URLSession.shared,
        tokenResolver: any LLMTokenResolver = DefaultLLMTokenResolver()
    ) {
        self.session = session
        self.tokenResolver = tokenResolver
    }

    func serverProvenance(config: LLMConfig) async -> ServerProvenance {
        guard let status = await status(config: config) else { return ServerProvenance() }
        var details: [String: String] = [:]
        if let build = Self.present(status.cacheBuildID) { details[Self.cacheBuildLabel] = build }
        if let instance = Self.present(status.instanceID) { details[Self.instanceLabel] = instance }
        return ServerProvenance(details: details)
    }

    func probeServingEngine(config _: LLMConfig) async -> ServerProvenance.Engine? { nil }

    private func status(config: LLMConfig) async -> SplashClient.StatusResponse? {
        guard let baseURL = URL(string: config.baseURLString) else { return nil }
        var request = URLRequest(url: baseURL.appendingPathComponent("status"))
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        request.applyLLMServerBearer(baseURL: config.baseURLString, resolver: tokenResolver)

        guard let (data, response) = try? await session.sessionData(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode)
        else { return nil }
        return try? JSONCoderFactory.makeWireDecoder().decode(SplashClient.StatusResponse.self, from: data)
    }

    private static func present(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
