import XCTest

@testable import NanoTeams

/// `BashPolicy` is `Codable` and round-trips through nowhere that carries a
/// credential. These pin the tolerant decoder (legacy / partial JSON), the full
/// round-trip, and the no-credential invariant the type's doc comment promises.
final class BashPolicyCodableTests: XCTestCase {

    func testFullRoundTrip() throws {
        let p = BashPolicy(
            mode: .auto,
            judgeEnabled: false,
            restrictionLevel: .strict,
            allowRules: ["git status"],
            askRules: ["npm"],
            denyRules: ["rm -rf *"],
            sandboxEnabled: false,
            sandboxPermissions: BashSandboxPermissions(workFolderWrite: false, everythingElseWrite: true),
            allowUnsandboxedFallback: true,
            judgeOverride: LLMOverride(baseURLString: "http://127.0.0.1:1", modelName: "judge"))
        let data = try JSONEncoder().encode(p)
        let decoded = try JSONDecoder().decode(BashPolicy.self, from: data)
        XCTAssertEqual(p, decoded)
    }

    func testLegacyJSON_decodesWithDefaults() throws {
        // A pre-split blob (only `mode`) must fill every newer field with safe
        // defaults via the tolerant decoder instead of throwing.
        let decoded = try JSONDecoder().decode(BashPolicy.self, from: Data(#"{"mode":"auto"}"#.utf8))
        XCTAssertEqual(decoded.mode, .auto)
        XCTAssertTrue(decoded.judgeEnabled, "judge defaults ON when absent from legacy JSON")
        XCTAssertEqual(decoded.restrictionLevel, BashConstants.defaultRestrictionLevel)
        XCTAssertTrue(decoded.allowRules.isEmpty)
        XCTAssertTrue(decoded.askRules.isEmpty)
        XCTAssertTrue(decoded.denyRules.isEmpty)
        XCTAssertTrue(decoded.sandboxEnabled, "sandbox defaults ON when absent from legacy JSON")
        XCTAssertEqual(decoded.sandboxPermissions, BashSandboxPermissions())
        XCTAssertFalse(decoded.allowUnsandboxedFallback)
        XCTAssertNil(decoded.judgeOverride)
    }

    func testEmptyJSON_decodesAllDefaults() throws {
        let decoded = try JSONDecoder().decode(BashPolicy.self, from: Data("{}".utf8))
        XCTAssertEqual(decoded, BashPolicy())
    }

    func testUnknownKeysIgnored() throws {
        let decoded = try JSONDecoder().decode(
            BashPolicy.self, from: Data(#"{"mode":"auto","unknownFutureKey":42}"#.utf8))
        XCTAssertEqual(decoded.mode, .auto)
    }

    func testLegacyManualRawValue_decodesToSemiAutomatic() throws {
        // The legacy `.manual` mode (read-only auto-allow + rule-driven) was renamed
        // to `.semiAutomatic`; the new `.manual` means "always confirm". The legacy
        // raw value `"manual"` therefore maps to `.semiAutomatic` so existing configs
        // keep their exact behavior with no migration, and the NEW always-confirm
        // mode carries a distinct raw value.
        XCTAssertEqual(BashExecutionMode(rawValue: "manual"), .semiAutomatic)
        XCTAssertEqual(BashExecutionMode.manual.rawValue, "alwaysConfirm")
        let decoded = try JSONDecoder().decode(BashPolicy.self, from: Data(#"{"mode":"manual"}"#.utf8))
        XCTAssertEqual(decoded.mode, .semiAutomatic)
    }

    func testRestrictionLevelOff_throwsDecodingError() {
        // `.off` was removed with no backward compatibility; legacy JSON with `"off"`
        // must fail strict `BashRestrictionLevel` decoding rather than silently migrating.
        XCTAssertThrowsError(
            try JSONDecoder().decode(BashPolicy.self, from: Data(#"{"restrictionLevel":"off"}"#.utf8))
        ) { error in
            XCTAssertTrue(error is DecodingError, "Expected DecodingError, got \(error)")
        }
    }

    func testJudgeEnabledAndSandboxEnabled_decodeIndependently() throws {
        for judge in [false, true] {
            for sandbox in [false, true] {
                let p = BashPolicy(mode: .auto, judgeEnabled: judge, sandboxEnabled: sandbox)
                let decoded = try JSONDecoder().decode(BashPolicy.self, from: try JSONEncoder().encode(p))
                XCTAssertEqual(decoded.judgeEnabled, judge)
                XCTAssertEqual(decoded.sandboxEnabled, sandbox)
            }
        }
    }

    func testEncodedJSON_carriesNoCredential() throws {
        // The bearer token lives only in the Keychain; an encoded policy (even with a
        // judge override) must never serialize a credential key.
        let p = BashPolicy(judgeOverride: LLMOverride(baseURLString: "http://h", modelName: "j"))
        let json = String(decoding: try JSONEncoder().encode(p), as: UTF8.self).lowercased()
        XCTAssertTrue(json.contains("judgeoverride"), "sanity: the override is actually encoded")
        // Not "credential" — it collides with the `credentialRead` sandbox grant.
        // Probe the actual bearer-token leak keys.
        for forbidden in ["bearer", "authorization", "apitoken", "api_token", "secret", "password"] {
            XCTAssertFalse(json.contains(forbidden), "encoded BashPolicy must not contain '\(forbidden)'")
        }
    }
}
