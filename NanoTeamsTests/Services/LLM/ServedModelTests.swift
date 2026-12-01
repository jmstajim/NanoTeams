import XCTest

@testable import NanoTeams

/// `ServedModel` — what a server that chooses its own model says it serves — and the two ways
/// it is read: off the provider client's listing (`SplashClient.ModelsResponse.servedModel`) and
/// off a reachability probe's body (`LLMProvider.servedModel(fromProbeBody:)`). The Splash body
/// is Splash 1.7.4's `GET /v1/models`, recorded from the live server 2026-11-30 (identical to
/// the one `SplashClientSurfaceTests` recorded the day before).
final class ServedModelTests: XCTestCase {

    private static let recordedSplashModels = #"{"object":"list","data":[{"id":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M","object":"model","created":0,"owned_by":"splash","max_model_len":131072,"context_length":131072,"vision":true,"input_modalities":["text","image","pdf"],"limits":{"request_bytes":134217728,"images":64,"image_bytes":33554432,"image_aspect":200,"pdf_bytes":67108864,"pdf_pages":64},"reasoning":{"thinks":true,"efforts":[],"default":null}}],"models":[{"name":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M","description":"Splash resident model","release_date":""}]}"#
    private static let recordedName = "unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M"

    /// Splash's alias shape (`--served-model-name`): the alias is listed FIRST and carries `root`.
    private static let aliasedListing = #"{"object":"list","data":[{"id":"local","owned_by":"splash","root":"org/model:Q4","context_length":65536},{"id":"org/model:Q4","owned_by":"splash","context_length":65536}]}"#

    private func served(_ names: [String], context: Int? = nil) throws -> ServedModel {
        try XCTUnwrap(ServedModel(names: names, contextLength: context))
    }

    // MARK: - The value

    func testInit_dropsBlankNames_andIsNilWhenNothingIsLeft() throws {
        XCTAssertNil(ServedModel(names: [], contextLength: 1))
        XCTAssertNil(ServedModel(names: ["", "  "], contextLength: 1))
        XCTAssertEqual(try served([" a ", "", "b"]).names, ["a", "b"])
    }

    /// A non-positive window is "not stated", never a window of zero tokens.
    func testInit_nonPositiveContext_isNotStated() throws {
        XCTAssertNil(try served(["a"], context: 0).contextLength)
        XCTAssertNil(try served(["a"], context: -5).contextLength)
        XCTAssertEqual(try served(["a"], context: 8192).contextLength, 8192)
    }

    /// Exactly as the request will send it: the wire carries the configured name untrimmed, and
    /// Splash 1.7.4 answers `' local '` with `404 model_not_found` (measured 2026-11-30).
    /// RED: trim before comparing → the check passes a name the server then refuses, and no row
    /// offers the fix.
    func testAnswers_theOwnName_andAnAlias_exactlyAsSent() throws {
        let model = try served(["org/model:Q4", "local"])
        XCTAssertTrue(model.answers(to: "org/model:Q4"))
        XCTAssertTrue(model.answers(to: "local"))
        XCTAssertFalse(model.answers(to: "  local\n"), "the request sends the whitespace too")
        XCTAssertFalse(model.answers(to: "LOCAL"), "the server matches names exactly")
        XCTAssertFalse(model.answers(to: "org/model"))
    }

    /// The server would accept a blank name as "the served model"; this never does.
    func testAnswers_aBlankName_isAnsweredByNone() throws {
        let model = try served(["m"])
        XCTAssertFalse(model.answers(to: ""))
        XCTAssertFalse(model.answers(to: "   "))
    }

    /// RED: suggest the last name → an alias is offered over the model's own name.
    func testSuggestedName_isTheFirstName() throws {
        XCTAssertEqual(try served(["own-a", "own-b", "alias"]).suggestedName, "own-a")
    }

    func testMismatch_isNilForAServedName_andNamesEverythingServedOtherwise() throws {
        let model = try served(["org/model:Q4", "local"])
        let config = LLMConfig(provider: .splash, baseURLString: "http://h:8000", modelName: "org/old:Q4")
        XCTAssertNil(model.mismatch(for: LLMConfig(provider: .splash, baseURLString: "http://h:8000", modelName: "local")))
        XCTAssertEqual(model.mismatch(for: config), ModelNotServed(
            provider: .splash, baseURLString: "http://h:8000", requested: "org/old:Q4",
            served: ["org/model:Q4", "local"]))
    }

    // MARK: - Off Splash's listing

    func testRecordedSplashListing_isOneModel_underItsName_withItsWindow() throws {
        let model = try XCTUnwrap(LLMProvider.splash.servedModel(fromProbeBody: Data(Self.recordedSplashModels.utf8)))
        XCTAssertEqual(model.names, [Self.recordedName])
        XCTAssertEqual(model.contextLength, 131_072)
    }

    /// The listing order puts the alias first; the model's own name still leads, so the name
    /// offered to a person is the model's, not the alias the server was started with.
    /// RED: take `data` in listing order → `names == ["local", "org/model:Q4"]`.
    func testAliasedListing_putsTheOwnNameFirst() throws {
        let listing = try JSONCoderFactory.makeWireDecoder()
            .decode(SplashClient.ModelsResponse.self, from: Data(Self.aliasedListing.utf8))
        let model = try XCTUnwrap(listing.servedModel)
        XCTAssertEqual(model.names, ["org/model:Q4", "local"])
        XCTAssertEqual(model.suggestedName, "org/model:Q4")
        XCTAssertEqual(model.contextLength, 65_536)
    }

    /// The tie rule, when several own names are listed: the first in the server's order.
    func testSeveralOwnNames_keepTheServersOrder() throws {
        let body = #"{"data":[{"id":"b","owned_by":"splash"},{"id":"alias","owned_by":"splash","root":"b"},{"id":"a","owned_by":"splash","context_length":4096}]}"#
        let listing = try JSONCoderFactory.makeWireDecoder()
            .decode(SplashClient.ModelsResponse.self, from: Data(body.utf8))
        let model = try XCTUnwrap(listing.servedModel)
        XCTAssertEqual(model.names, ["b", "a", "alias"])
        XCTAssertEqual(model.suggestedName, "b")
        XCTAssertEqual(model.contextLength, 4096, "one model, so another entry's window stands in when the first states none")
    }

    /// A listing of aliases only still names a model, and takes its window from an alias.
    func testAliasOnlyListing_isStillTheModel() throws {
        let body = #"{"data":[{"id":"local","owned_by":"splash","root":"org/m","context_length":2048}]}"#
        let listing = try JSONCoderFactory.makeWireDecoder()
            .decode(SplashClient.ModelsResponse.self, from: Data(body.utf8))
        let model = try XCTUnwrap(listing.servedModel)
        XCTAssertEqual(model.names, ["local"])
        XCTAssertEqual(model.contextLength, 2048)
    }

    // MARK: - Off a probe body, per provider

    /// LM Studio and Ollama name the model in the request: their listings are catalogues, and
    /// there is no served model to read — whatever the body. RED: decode Splash's shape for every
    /// provider → an LM Studio slot pointed at a Splash server is shown a "serves" row.
    func testProbeBody_onAProviderThatNamesTheModel_saysNothing() {
        let body = Data(Self.recordedSplashModels.utf8)
        XCTAssertNil(LLMProvider.lmStudio.servedModel(fromProbeBody: body))
        XCTAssertNil(LLMProvider.ollama.servedModel(fromProbeBody: body))
    }

    /// Another server's 2xx on Splash's path, a page, or nothing: never a served model.
    func testProbeBody_notSplashsOwn_saysNothing() {
        let bodies = [
            #"{"object":"list","data":[{"id":"qwen3.5-9b","object":"model","owned_by":"organization_owner"}]}"#,
            #"{"data":[]}"#,
            "<!doctype html><html><title>Splash</title></html>",
            "",
        ]
        for body in bodies {
            XCTAssertNil(LLMProvider.splash.servedModel(fromProbeBody: Data(body.utf8)), body)
        }
    }
}
