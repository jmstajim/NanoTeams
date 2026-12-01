import Foundation

/// The Downloaded Models card's answer for Splash: there is nothing here to list or delete.
///
/// Splash exposes no route for what is on disk — `/v1/models` names the one model the server is
/// SERVING, which is a different fact — and none to remove a model; it installs and keeps its
/// own files. So this store lists nothing and says why
/// deletion is unavailable, instead of presenting the served model as "the downloaded models"
/// or pretending to a capability the server does not offer. No request is made.
nonisolated struct SplashDownloadedModelStore: DownloadedModelStore {

    /// Why the card offers no delete, in the card's own voice.
    static let unavailableReason =
        "Splash manages its own model files and offers no way to list or remove them from another app."

    /// What `delete` throws if something calls it anyway: the capability said unavailable, so
    /// reaching here is a caller that did not ask.
    struct DeletionUnavailable: LocalizedError, Equatable {
        var errorDescription: String? { SplashDownloadedModelStore.unavailableReason }
    }

    func listDownloaded(config _: LLMConfig) async throws -> [DownloadedModel] { [] }

    func deletionCapability(config _: LLMConfig) async -> DownloadedModelDeletion {
        .unavailable(reason: Self.unavailableReason)
    }

    func delete(modelID _: String, config _: LLMConfig) async throws {
        throw DeletionUnavailable()
    }

    func storageLocationDescription(config _: LLMConfig) async -> String? { nil }
}
