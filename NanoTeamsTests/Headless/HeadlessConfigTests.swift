import XCTest

@testable import NanoTeams

/// `HeadlessConfig` decoding, with emphasis on the provider field.
///
/// It used to be `String?` resolved via `flatMap(LLMProvider.init(rawValue:)) ?? .lmStudio`,
/// so `"ollama "` or `"Ollama"` silently ran a 10-minute job against LM Studio.
final class HeadlessConfigTests: XCTestCase {

    private func decode(_ json: String) throws -> HeadlessConfig {
        try JSONCoderFactory.makeWireDecoder().decode(HeadlessConfig.self, from: Data(json.utf8))
    }

    private let minimal = """
    {"projectPath":"/p","taskTitle":"T","supervisorTask":"S"}
    """

    // MARK: - Provider

    func testProvider_omitted_resolvesToLMStudio() throws {
        let c = try decode(minimal)
        XCTAssertNil(c.provider)
        XCTAssertEqual(c.resolvedProvider, .lmStudio)
        XCTAssertEqual(c.resolvedBaseURL, LLMProvider.lmStudio.defaultBaseURL)
        XCTAssertEqual(c.resolvedModel, LLMProvider.lmStudio.defaultModel)
    }

    func testProvider_ollama_decodesAndDrivesTheResolvedDefaults() throws {
        let c = try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","provider":"ollama"}
        """)
        XCTAssertEqual(c.resolvedProvider, .ollama)
        XCTAssertEqual(c.resolvedBaseURL, LLMProvider.ollama.defaultBaseURL)
        XCTAssertEqual(c.resolvedModel, LLMProvider.ollama.defaultModel)
    }

    /// The regression: a typo must fail at load, not 20 minutes into a run
    /// against the wrong server. The message has to name both the bad value and
    /// the legal set, or the operator cannot act on it.
    func testProvider_unknownValue_failsLoudlyNamingTheLegalValues() {
        XCTAssertThrowsError(try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","provider":"lmstdio"}
        """)) { error in
            let text = "\(error)"
            XCTAssertTrue(text.contains("lmstdio"), "must quote the offending value: \(text)")
            for provider in LLMProvider.allCases {
                XCTAssertTrue(text.contains(provider.rawValue),
                              "must list \(provider.rawValue): \(text)")
            }
        }
    }

    /// Case matters — `LLMProvider` raw values are exact, and accepting
    /// `"Ollama"` here would diverge from every other provider decode site.
    func testProvider_wrongCase_isRejectedRatherThanSilentlyDegraded() {
        XCTAssertThrowsError(try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","provider":"Ollama"}
        """))
    }

    func testProvider_roundTripsThroughEncode() throws {
        let c = try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","provider":"ollama"}
        """)
        let data = try JSONCoderFactory.makeWireEncoder().encode(c)
        XCTAssertEqual(try decode(String(decoding: data, as: UTF8.self)).provider, .ollama)
    }

    // MARK: - Required fields and legacy migration

    func testMissingRequiredField_throws() {
        XCTAssertThrowsError(try decode("""
        {"taskTitle":"T","supervisorTask":"S"}
        """))
    }

    /// Pre-rename configs used `projectDescription`; re-encoding completes the
    /// migration in place rather than round-tripping the dead key forever.
    func testLegacyProjectDescription_isAcceptedAndNotReWritten() throws {
        let c = try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","projectDescription":"legacy"}
        """)
        XCTAssertEqual(c.workFolderContext, "legacy")

        let json = String(decoding: try JSONCoderFactory.makeWireEncoder().encode(c), as: UTF8.self)
        XCTAssertTrue(json.contains("workFolderContext"))
        XCTAssertFalse(json.contains("projectDescription"))
    }

    // MARK: - The tracked sample

    /// `.gitignore` excludes `.nanoteams/` at every depth, so the only viable
    /// home for a committed example is `Fixtures/`. It must stay decodable —
    /// a sample that no longer parses is worse than none.
    // MARK: - bashMode (typed, like provider) and the in-memory configuration

    @MainActor func testBashMode_omitted_isNil_andTheRunnerResolvesTheFreshDefault() async throws {
        let c = try decode(minimal)
        XCTAssertNil(c.bashMode)
        XCTAssertEqual(HeadlessRunner.makeConfiguration(config: c).bashMode, BashConstants.defaultMode,
                       "absent ⇒ the fresh-install default the in-memory storage holds, never the app's setting")
    }

    /// `manual` is Semi-automatic (the legacy raw value); Manual is `alwaysConfirm`.
    @MainActor func testBashMode_decodesByRawValue_andReachesTheConfiguration() async throws {
        let semi = try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","bashMode":"manual"}
        """)
        XCTAssertEqual(semi.bashMode, .semiAutomatic)
        XCTAssertEqual(HeadlessRunner.makeConfiguration(config: semi).bashMode, .semiAutomatic)
        let manual = try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","bashMode":"alwaysConfirm"}
        """)
        XCTAssertEqual(manual.bashMode, .manual)
    }

    func testBashMode_unknownValue_failsLoudlyNamingTheLegalValues() {
        XCTAssertThrowsError(try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","bashMode":"semi-automatic"}
        """)) { error in
            let text = "\(error)"
            XCTAssertTrue(text.contains("semi-automatic"), "must quote the offending value: \(text)")
            for mode in BashExecutionMode.allCases {
                XCTAssertTrue(text.contains(mode.rawValue), "must list \(mode.rawValue): \(text)")
            }
        }
    }

    func testBashMode_roundTripsThroughEncode() throws {
        let c = try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","bashMode":"auto"}
        """)
        let data = try JSONCoderFactory.makeWireEncoder().encode(c)
        let back = try JSONCoderFactory.makeWireDecoder().decode(HeadlessConfig.self, from: data)
        XCTAssertEqual(back.bashMode, .auto)
        XCTAssertNil(try JSONCoderFactory.makeWireDecoder().decode(HeadlessConfig.self,
                                                                   from: try JSONCoderFactory.makeWireEncoder().encode(try decode(minimal))).bashMode,
                     "an absent mode is not written back as a default")
    }

    /// The whole point of the in-memory configuration: the test host is `NanoTeams.app`, so
    /// `UserDefaults.standard` is the developer's live preferences. The runner's
    /// configuration must neither read them nor write them. Read-only on the real domain —
    /// the assertion is that a write to the RUNNER's configuration changes nothing there.
    @MainActor func testMakeConfiguration_isIsolatedFromTheAppsUserDefaults_inBothDirections() async throws {
        let key = UserDefaultsKeys.bashMode
        let before = UserDefaults.standard.string(forKey: key)

        let c = try decode(minimal)
        let configuration = HeadlessRunner.makeConfiguration(config: c)
        XCTAssertEqual(configuration.bashMode, BashConstants.defaultMode,
                       "must not read the developer's setting (which may well differ)")
        configuration.bashMode = .auto
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), before,
                       "a write to the runner's configuration must not reach the app's preferences")

        XCTAssertEqual(configuration.computerUseMode, .manual, "the fresh-install computer-use mode")
        XCTAssertEqual(configuration.bashJudgeEnabled, BashConstants.defaultJudgeEnabled)
        XCTAssertEqual(configuration.bashRestrictionLevel, BashConstants.defaultRestrictionLevel)
        XCTAssertEqual(configuration.bashSandboxEnabled, BashConstants.defaultSandboxEnabled)
        XCTAssertTrue(configuration.loggingEnabled, "the two per-run logs are what the audit reads")
        XCTAssertEqual(configuration.llmProvider, c.resolvedProvider)
        XCTAssertEqual(configuration.llmBaseURLString, c.resolvedBaseURL)
        XCTAssertEqual(configuration.llmModelName, c.resolvedModel)
    }

    func testTrackedSampleConfig_decodes() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()            // Headless/
            .deletingLastPathComponent()            // NanoTeamsTests/
            .appendingPathComponent("Fixtures/Headless/headless_task.sample.json")
        let data = try Data(contentsOf: url)
        let c = try JSONCoderFactory.makeWireDecoder().decode(HeadlessConfig.self, from: data)
        XCTAssertFalse(c.taskTitle.isEmpty)
        XCTAssertFalse(c.supervisorTask.isEmpty)
        XCTAssertEqual(c.resolvedProvider, .ollama, "the sample names the served tuple of record: `ornith-1.5:35b` on Ollama (2026-09-07)")
        XCTAssertEqual(c.resolvedModel, "ornith-1.5:35b")
        XCTAssertEqual(c.bashMode, .manual, "the sample spells the Manual raw value out so a reader sees it")
    }


    // MARK: - toolCallingPreference (typed, like provider and bashMode; 2026-09-13)

    @MainActor func testToolCallingPreference_omitted_isNil_andTheRunnerResolvesAuto() async throws {
        let c = try decode(minimal)
        XCTAssertNil(c.toolCallingPreference)
        XCTAssertEqual(HeadlessRunner.makeConfiguration(config: c).toolCallingPreference, .auto,
                       "absent ⇒ the fresh-install default: ask the provider")
    }

    @MainActor func testToolCallingPreference_decodesByRawValue_andReachesTheConfiguration() async throws {
        let native = try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","toolCallingPreference":"native"}
        """)
        XCTAssertEqual(native.toolCallingPreference, .native)
        XCTAssertEqual(HeadlessRunner.makeConfiguration(config: native).toolCallingPreference, .native)
        let taught = try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","toolCallingPreference":"promptTaught"}
        """)
        XCTAssertEqual(taught.toolCallingPreference, .promptTaught)
        XCTAssertEqual(HeadlessRunner.makeConfiguration(config: taught).toolCallingPreference, .promptTaught)
    }

    /// The A/B knob of the wave's REC.10 measurement: a typo must not silently run the
    /// wrong arm.
    func testToolCallingPreference_unknownValue_failsLoudlyNamingTheLegalValues() {
        XCTAssertThrowsError(try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","toolCallingPreference":"harmony"}
        """)) { error in
            let text = "\(error)"
            XCTAssertTrue(text.contains("harmony"), "must quote the offending value: \(text)")
            for preference in ToolCallingPreference.allCases {
                XCTAssertTrue(text.contains(preference.rawValue), "must list \(preference.rawValue): \(text)")
            }
        }
    }

    func testToolCallingPreference_roundTripsThroughEncode() throws {
        let c = try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","toolCallingPreference":"auto"}
        """)
        let data = try JSONCoderFactory.makeWireEncoder().encode(c)
        let back = try JSONCoderFactory.makeWireDecoder().decode(HeadlessConfig.self, from: data)
        XCTAssertEqual(back.toolCallingPreference, .auto)
        let absent = try JSONCoderFactory.makeWireDecoder().decode(
            HeadlessConfig.self, from: try JSONCoderFactory.makeWireEncoder().encode(try decode(minimal)))
        XCTAssertNil(absent.toolCallingPreference, "an absent preference is not written back as a default")
    }

    // MARK: - bashJudgeEnabled, bashRestrictionLevel, bashSandboxEnabled

    @MainActor func testBashJudgeAndSandbox_omitted_areNil_andRunnerResolvesFreshDefaults() throws {
        let c = try decode(minimal)
        XCTAssertNil(c.bashJudgeEnabled)
        XCTAssertNil(c.bashRestrictionLevel)
        XCTAssertNil(c.bashSandboxEnabled)

        let configuration = HeadlessRunner.makeConfiguration(config: c)
        XCTAssertEqual(configuration.bashJudgeEnabled, BashConstants.defaultJudgeEnabled)
        XCTAssertTrue(configuration.bashJudgeEnabled)
        XCTAssertEqual(configuration.bashRestrictionLevel, BashConstants.defaultRestrictionLevel)
        XCTAssertEqual(configuration.bashRestrictionLevel, .standard)
        XCTAssertEqual(configuration.bashSandboxEnabled, BashConstants.defaultSandboxEnabled)
        XCTAssertTrue(configuration.bashSandboxEnabled)
        XCTAssertTrue(configuration.bashPolicy.judgeEnabled)
        XCTAssertEqual(configuration.bashPolicy.restrictionLevel, .standard)
        XCTAssertTrue(configuration.bashPolicy.sandboxEnabled)
    }

    @MainActor func testBashJudgeAndSandbox_allFourCombinations_reachConfigurationIndependently() throws {
        let combinations: [(judge: Bool, sandbox: Bool)] = [
            (true, true),
            (false, false),
            (true, false),
            (false, true),
        ]

        for combo in combinations {
            let c = try decode("""
            {
              "projectPath": "/p",
              "taskTitle": "T",
              "supervisorTask": "S",
              "bashJudgeEnabled": \(combo.judge),
              "bashSandboxEnabled": \(combo.sandbox)
            }
            """)
            XCTAssertEqual(c.bashJudgeEnabled, combo.judge)
            XCTAssertEqual(c.bashSandboxEnabled, combo.sandbox)
            XCTAssertNil(c.bashRestrictionLevel)

            let configuration = HeadlessRunner.makeConfiguration(config: c)
            XCTAssertEqual(configuration.bashJudgeEnabled, combo.judge)
            XCTAssertEqual(configuration.bashSandboxEnabled, combo.sandbox)
            XCTAssertEqual(configuration.bashRestrictionLevel, .standard,
                           "toggling judge/sandbox must not alter restriction level")
            XCTAssertEqual(configuration.bashPolicy.judgeEnabled, combo.judge)
            XCTAssertEqual(configuration.bashPolicy.sandboxEnabled, combo.sandbox)
        }
    }

    @MainActor func testBashRestrictionLevel_decodesValidValues_andReachesConfiguration() throws {
        for level in [BashRestrictionLevel.permissive, .standard, .strict] {
            let c = try decode("""
            {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","bashRestrictionLevel":"\(level.rawValue)"}
            """)
            XCTAssertEqual(c.bashRestrictionLevel, level)
            let configuration = HeadlessRunner.makeConfiguration(config: c)
            XCTAssertEqual(configuration.bashRestrictionLevel, level)
            XCTAssertEqual(configuration.bashPolicy.restrictionLevel, level)
            XCTAssertTrue(configuration.bashJudgeEnabled)
            XCTAssertTrue(configuration.bashSandboxEnabled)
        }
    }

    func testBashRestrictionLevel_legacyOff_isRejectedNamingLegalValues() {
        XCTAssertThrowsError(try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","bashRestrictionLevel":"off"}
        """)) { error in
            let text = "\(error)"
            XCTAssertTrue(text.contains("off"), "must quote the offending value: \(text)")
            for level in BashRestrictionLevel.allCases {
                XCTAssertTrue(text.contains(level.rawValue), "must list \(level.rawValue): \(text)")
            }
        }
    }

    func testBashRestrictionLevel_unknownValue_failsLoudlyNamingLegalValues() {
        XCTAssertThrowsError(try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","bashRestrictionLevel":"bogus"}
        """)) { error in
            let text = "\(error)"
            XCTAssertTrue(text.contains("bogus"), "must quote the offending value: \(text)")
            for level in BashRestrictionLevel.allCases {
                XCTAssertTrue(text.contains(level.rawValue), "must list \(level.rawValue): \(text)")
            }
        }
    }

    func testBashJudgeSandboxAndRestrictionLevel_roundTripThroughEncode() throws {
        let c = try decode("""
        {
          "projectPath": "/p",
          "taskTitle": "T",
          "supervisorTask": "S",
          "bashJudgeEnabled": false,
          "bashRestrictionLevel": "strict",
          "bashSandboxEnabled": false
        }
        """)
        let data = try JSONCoderFactory.makeWireEncoder().encode(c)
        let back = try JSONCoderFactory.makeWireDecoder().decode(HeadlessConfig.self, from: data)
        XCTAssertEqual(back.bashJudgeEnabled, false)
        XCTAssertEqual(back.bashRestrictionLevel, .strict)
        XCTAssertEqual(back.bashSandboxEnabled, false)

        let absent = try JSONCoderFactory.makeWireDecoder().decode(
            HeadlessConfig.self, from: try JSONCoderFactory.makeWireEncoder().encode(try decode(minimal)))
        XCTAssertNil(absent.bashJudgeEnabled, "absent bashJudgeEnabled must not be written back as a default")
        XCTAssertNil(absent.bashRestrictionLevel, "absent bashRestrictionLevel must not be written back as a default")
        XCTAssertNil(absent.bashSandboxEnabled, "absent bashSandboxEnabled must not be written back as a default")
    }

    // MARK: - computerUseMode, computerUseJudgeEnabled, computerUseRestrictionLevel

    @MainActor func testComputerUse_omitted_areNil_andRunnerResolvesFreshDefaults() throws {
        let c = try decode(minimal)
        XCTAssertNil(c.computerUseMode)
        XCTAssertNil(c.computerUseJudgeEnabled)
        XCTAssertNil(c.computerUseRestrictionLevel)

        let configuration = HeadlessRunner.makeConfiguration(config: c)
        XCTAssertEqual(configuration.computerUseMode, ComputerUseConstants.defaultMode)
        XCTAssertEqual(configuration.computerUseMode, .manual)
        XCTAssertEqual(configuration.computerUseJudgeEnabled, ComputerUsePolicy.defaultJudgeEnabled)
        XCTAssertTrue(configuration.computerUseJudgeEnabled)
        XCTAssertEqual(configuration.computerUseRestrictionLevel, ComputerUseConstants.defaultRestrictionLevel)
        XCTAssertEqual(configuration.computerUseRestrictionLevel, .standard)
        XCTAssertTrue(configuration.computerUsePolicy.judgeEnabled)
        XCTAssertEqual(configuration.computerUsePolicy.restrictionLevel, .standard)
    }

    @MainActor func testComputerUse_decodesValidValues_andReachesConfiguration() throws {
        for mode in ComputerUseMode.allCases {
            for judgeEnabled in [true, false] {
                for level in ComputerUseRestrictionLevel.allCases {
                    let c = try decode("""
                    {
                      "projectPath": "/p",
                      "taskTitle": "T",
                      "supervisorTask": "S",
                      "computerUseMode": "\(mode.rawValue)",
                      "computerUseJudgeEnabled": \(judgeEnabled),
                      "computerUseRestrictionLevel": "\(level.rawValue)"
                    }
                    """)
                    XCTAssertEqual(c.computerUseMode, mode)
                    XCTAssertEqual(c.computerUseJudgeEnabled, judgeEnabled)
                    XCTAssertEqual(c.computerUseRestrictionLevel, level)

                    let configuration = HeadlessRunner.makeConfiguration(config: c)
                    XCTAssertEqual(configuration.computerUseMode, mode)
                    XCTAssertEqual(configuration.computerUseJudgeEnabled, judgeEnabled)
                    XCTAssertEqual(configuration.computerUseRestrictionLevel, level)
                    XCTAssertEqual(configuration.computerUsePolicy.mode, mode)
                    XCTAssertEqual(configuration.computerUsePolicy.judgeEnabled, judgeEnabled)
                    XCTAssertEqual(configuration.computerUsePolicy.restrictionLevel, level)
                }
            }
        }
    }

    func testComputerUseMode_unknownValue_failsLoudlyNamingLegalValues() {
        XCTAssertThrowsError(try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","computerUseMode":"semi-automatic"}
        """)) { error in
            let text = "\(error)"
            XCTAssertTrue(text.contains("semi-automatic"), "must quote the offending value: \(text)")
            for mode in ComputerUseMode.allCases {
                XCTAssertTrue(text.contains(mode.rawValue), "must list \(mode.rawValue): \(text)")
            }
        }
    }

    func testComputerUseRestrictionLevel_legacyOff_isRejectedNamingLegalValues() {
        XCTAssertThrowsError(try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","computerUseRestrictionLevel":"off"}
        """)) { error in
            let text = "\(error)"
            XCTAssertTrue(text.contains("off"), "must quote the offending value: \(text)")
            for level in ComputerUseRestrictionLevel.allCases {
                XCTAssertTrue(text.contains(level.rawValue), "must list \(level.rawValue): \(text)")
            }
        }
    }

    func testComputerUseRestrictionLevel_unknownValue_failsLoudlyNamingLegalValues() {
        XCTAssertThrowsError(try decode("""
        {"projectPath":"/p","taskTitle":"T","supervisorTask":"S","computerUseRestrictionLevel":"bogus"}
        """)) { error in
            let text = "\(error)"
            XCTAssertTrue(text.contains("bogus"), "must quote the offending value: \(text)")
            for level in ComputerUseRestrictionLevel.allCases {
                XCTAssertTrue(text.contains(level.rawValue), "must list \(level.rawValue): \(text)")
            }
        }
    }

    func testComputerUse_roundTripThroughEncode() throws {
        let c = try decode("""
        {
          "projectPath": "/p",
          "taskTitle": "T",
          "supervisorTask": "S",
          "computerUseMode": "auto",
          "computerUseJudgeEnabled": false,
          "computerUseRestrictionLevel": "strict"
        }
        """)
        let data = try JSONCoderFactory.makeWireEncoder().encode(c)
        let back = try JSONCoderFactory.makeWireDecoder().decode(HeadlessConfig.self, from: data)
        XCTAssertEqual(back.computerUseMode, .auto)
        XCTAssertEqual(back.computerUseJudgeEnabled, false)
        XCTAssertEqual(back.computerUseRestrictionLevel, .strict)

        let absent = try JSONCoderFactory.makeWireDecoder().decode(
            HeadlessConfig.self, from: try JSONCoderFactory.makeWireEncoder().encode(try decode(minimal)))
        XCTAssertNil(absent.computerUseMode, "absent computerUseMode must not be written back as a default")
        XCTAssertNil(absent.computerUseJudgeEnabled, "absent computerUseJudgeEnabled must not be written back as a default")
        XCTAssertNil(absent.computerUseRestrictionLevel, "absent computerUseRestrictionLevel must not be written back as a default")
    }
}
