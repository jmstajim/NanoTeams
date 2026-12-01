import Foundation

/// Dispatches provenance questions on `config.provider`, mirroring `LLMClientRouter`'s shape so
/// there is one dispatch idiom in the codebase rather than two.
///
/// Unlike that router, every member here IS provider-polymorphic: there is no lifecycle surface
/// that only one server understands, because "what version are you" is a question both answer —
/// just not on the same transport.
nonisolated struct ServerProvenanceRouter: ServerProvenanceProbe {

    private let lmStudioProbe: any ServerProvenanceProbe
    private let ollamaProbe: any ServerProvenanceProbe
    private let splashProbe: any ServerProvenanceProbe

    /// The production router: every provider's real probe.
    init() {
        self.init(
            lmStudioProbe: LMStudioServerProvenanceProbe(), ollamaProbe: OllamaServerProvenanceProbe(),
            splashProbe: SplashServerProvenanceProbe())
    }

    /// A router over GIVEN probes — every slot named, none defaulted (CLAUDE.md #49).
    init(
        lmStudioProbe: any ServerProvenanceProbe,
        ollamaProbe: any ServerProvenanceProbe,
        splashProbe: any ServerProvenanceProbe
    ) {
        self.lmStudioProbe = lmStudioProbe
        self.ollamaProbe = ollamaProbe
        self.splashProbe = splashProbe
    }

    private func probe(for provider: LLMProvider) -> any ServerProvenanceProbe {
        switch provider {
        case .lmStudio: lmStudioProbe
        case .ollama: ollamaProbe
        case .splash: splashProbe
        }
    }

    func serverProvenance(config: LLMConfig) async -> ServerProvenance {
        await probe(for: config.provider).serverProvenance(config: config)
    }

    func probeServingEngine(config: LLMConfig) async -> ServerProvenance.Engine? {
        await probe(for: config.provider).probeServingEngine(config: config)
    }
}
