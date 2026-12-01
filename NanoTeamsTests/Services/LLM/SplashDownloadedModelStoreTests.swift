import XCTest

@testable import NanoTeams

/// `SplashDownloadedModelStore` — a provider with nothing to list or delete says so instead of
/// presenting the served model as a download. The sentence claims no Splash app or command: the
/// one fact read from the server is that it has no route for either.
final class SplashDownloadedModelStoreTests: XCTestCase {

    private var config: LLMConfig {
        LLMConfig(provider: .splash, baseURLString: "http://127.0.0.1:8000", modelName: "m")
    }

    func testListsNothing_andOffersNoDeletion_withTheReason() async throws {
        let store = SplashDownloadedModelStore()
        let listed = try await store.listDownloaded(config: config)
        let capability = await store.deletionCapability(config: config)
        let location = await store.storageLocationDescription(config: config)

        XCTAssertEqual(listed, [])
        XCTAssertEqual(capability, .unavailable(reason: SplashDownloadedModelStore.unavailableReason))
        XCTAssertFalse(capability.isAvailable)
        XCTAssertNil(capability.confirmationDetail)
        XCTAssertNil(location)
        XCTAssertEqual(
            SplashDownloadedModelStore.unavailableReason,
            "Splash manages its own model files and offers no way to list or remove them from another app.")
    }

    func testDelete_isRefused_withTheSameReason() async {
        do {
            try await SplashDownloadedModelStore().delete(modelID: "m", config: config)
            XCTFail("Splash offers no delete")
        } catch {
            XCTAssertEqual(error as? SplashDownloadedModelStore.DeletionUnavailable, .init())
            XCTAssertEqual(
                (error as? LocalizedError)?.errorDescription, SplashDownloadedModelStore.unavailableReason)
        }
    }

    /// The production router reaches this store for the provider — no request, nothing listed.
    func testProductionRouter_resolvesSplashToThisStore() async throws {
        let router = DownloadedModelStoreRouter()
        let listed = try await router.listDownloaded(config: config)
        let capability = await router.deletionCapability(config: config)
        XCTAssertEqual(listed, [])
        XCTAssertEqual(capability, .unavailable(reason: SplashDownloadedModelStore.unavailableReason))
    }
}
