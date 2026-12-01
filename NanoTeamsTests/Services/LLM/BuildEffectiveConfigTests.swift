//
//  BuildEffectiveConfigTests.swift
//  NanoTeamsTests
//
//  Tests for LLMExecutionService.buildEffectiveConfig() — static method that applies
//  per-role LLM overrides to the global config.
//

import XCTest
@testable import NanoTeams

@MainActor
final class BuildEffectiveConfigTests: XCTestCase {

    // MARK: - Helpers

    /// Creates a global config with deterministic non-default values
    /// so tests can distinguish "came from global" vs "came from provider default".
    private func makeGlobalConfig(
        baseURLString: String? = nil,
        modelName: String? = nil,
        temperature: Double? = 0.7
    ) -> LLMConfig {
        LLMConfig(
            provider: .lmStudio,
            baseURLString: baseURLString ?? "http://custom-global:9999",
            modelName: modelName ?? "global-model-v1",
            temperature: temperature
        )
    }

    // MARK: - 1. No Override

    func testNoOverride_returnsGlobalConfig() {
        let global = makeGlobalConfig()

        let result = LLMExecutionService.buildEffectiveConfig(
            globalConfig: global,
            roleOverride: nil
        )

        XCTAssertEqual(result.provider, global.provider)
        XCTAssertEqual(result.baseURLString, global.baseURLString)
        XCTAssertEqual(result.modelName, global.modelName)
        XCTAssertEqual(result.temperature, global.temperature)
    }

    func testEmptyOverride_returnsGlobalConfig() {
        let global = makeGlobalConfig()
        let emptyOverride = LLMOverride()
        XCTAssertTrue(emptyOverride.isEmpty, "Precondition: override with all nils should be empty")

        let result = LLMExecutionService.buildEffectiveConfig(
            globalConfig: global,
            roleOverride: emptyOverride
        )

        XCTAssertEqual(result.provider, global.provider)
        XCTAssertEqual(result.baseURLString, global.baseURLString)
        XCTAssertEqual(result.modelName, global.modelName)
        XCTAssertEqual(result.temperature, global.temperature)
    }

    // MARK: - 2. Model/BaseURL Override Only

    func testOverrideModelOnly_usesOverrideModelWithGlobalBaseURL() {
        let global = makeGlobalConfig()
        let override = LLMOverride(modelName: "special-model-v2")

        let result = LLMExecutionService.buildEffectiveConfig(
            globalConfig: global,
            roleOverride: override
        )

        XCTAssertEqual(result.provider, global.provider, "Provider should remain global")
        XCTAssertEqual(result.baseURLString, global.baseURLString, "BaseURL should remain global")
        XCTAssertEqual(result.modelName, "special-model-v2", "Model should come from override")
        XCTAssertEqual(result.temperature, global.temperature, "Temperature should remain global")
    }

    func testOverrideBaseURLOnly_usesOverrideBaseURLWithGlobalModel() {
        let global = makeGlobalConfig()
        let override = LLMOverride(baseURLString: "http://override-server:5555")

        let result = LLMExecutionService.buildEffectiveConfig(
            globalConfig: global,
            roleOverride: override
        )

        XCTAssertEqual(result.provider, global.provider, "Provider should remain global")
        XCTAssertEqual(result.baseURLString, "http://override-server:5555", "BaseURL should come from override")
        XCTAssertEqual(result.modelName, global.modelName, "Model should remain global")
    }

    // MARK: - 3. Temperature passthrough

    func testTemperaturePreservedFromGlobal_whenOnlyModelOverridden() {
        let global = makeGlobalConfig(temperature: 0.3)
        let override = LLMOverride(modelName: "fast-model")

        let result = LLMExecutionService.buildEffectiveConfig(
            globalConfig: global,
            roleOverride: override
        )

        XCTAssertEqual(result.temperature, 0.3,
                       "Temperature should fall back to global when not overridden")
    }

    // MARK: - 4. Provider resolution

    func testURLOnlyOverride_preservesGlobalOllamaProvider() {
        // Pre-fix this hardcoded `.lmStudio`, silently discarding even the
        // global provider — a URL-only override on a global-Ollama setup
        // would have spoken the wrong wire format.
        let global = LLMConfig(
            provider: .ollama,
            baseURLString: "http://127.0.0.1:11434",
            modelName: "gpt-oss:20b"
        )
        let override = LLMOverride(baseURLString: "http://other-ollama:11434")

        let result = LLMExecutionService.buildEffectiveConfig(
            globalConfig: global,
            roleOverride: override
        )

        XCTAssertEqual(result.provider, .ollama)
        XCTAssertEqual(result.baseURLString, "http://other-ollama:11434")
    }

    func testOverrideProvider_winsOverGlobal() {
        let global = makeGlobalConfig() // .lmStudio
        let override = LLMOverride(
            baseURLString: "http://127.0.0.1:11434",
            modelName: "gpt-oss:20b",
            provider: .ollama
        )

        let result = LLMExecutionService.buildEffectiveConfig(
            globalConfig: global,
            roleOverride: override
        )

        XCTAssertEqual(result.provider, .ollama,
                       "The override's provider decides the wire format for its URL")
    }


    // MARK: - Tool-calling mode (2026-09-13)

    /// The mode is resolved ONCE (`resolveToolCallingMode`) and stamped on the global config;
    /// an override that swaps the model or the server must carry it through, or a per-role
    /// override would silently fall back to the prompt-taught protocol.
    func testOverride_copiesTheToolCallingMode() {
        var global = makeGlobalConfig()
        global.toolCallingMode = .native

        XCTAssertEqual(
            LLMExecutionService.buildEffectiveConfig(
                globalConfig: global, roleOverride: LLMOverride(modelName: "other")).toolCallingMode,
            .native)
        XCTAssertEqual(
            LLMExecutionService.buildEffectiveConfig(
                globalConfig: global,
                roleOverride: LLMOverride(baseURLString: "http://other:1", provider: .ollama)).toolCallingMode,
            .native)
        XCTAssertEqual(
            LLMExecutionService.buildEffectiveConfig(globalConfig: global, roleOverride: nil).toolCallingMode,
            .native)
    }

    func testDefaultMode_isPromptTaught_theFailClosedProtocol() {
        XCTAssertEqual(makeGlobalConfig().toolCallingMode, .promptTaught)
        XCTAssertEqual(
            LLMExecutionService.buildEffectiveConfig(
                globalConfig: makeGlobalConfig(), roleOverride: LLMOverride(modelName: "m")).toolCallingMode,
            .promptTaught)
    }

    // MARK: - An override a newer build wrote

    /// The role runs on the global config whole, and its failures name the global slot.
    ///
    /// RED: resolve on `isEmpty` → the slot reads `.roleOverride`, and a mismatch tells the person
    /// to fix the role's LLM tab, which shows no override.
    func testResolveEffectiveConfig_anUnreadableOverride_isTheGlobalSlot() throws {
        let json = #"{"baseURLString":"http://127.0.0.1:9100","modelName":"m","provider":"futureProvider"}"#
        let override = try JSONDecoder().decode(LLMOverride.self, from: Data(json.utf8))
        let global = LLMConfig(provider: .ollama, baseURLString: "http://127.0.0.1:11434", modelName: "g")
        let resolved = LLMExecutionService.resolveEffectiveConfig(globalConfig: global, roleOverride: override)
        XCTAssertEqual(resolved.config, global)
        XCTAssertEqual(resolved.slot, .global)
    }
}
