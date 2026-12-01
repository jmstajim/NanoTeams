import XCTest

@testable import NanoTeams

/// `ServedModelMismatch` — the "Splash serves 'Y' now — [Use this model]" row — as a full table
/// over its inputs, the one action's effect on each slot that shows it (Settings → LLM, a role's
/// LLM tab, Vision, the judge and team-generation overrides; the Autovisor manager's is in
/// `OrchestratorCoreTailTests`), and which drafts and slots have a target of their own to show it
/// for (`ModelFieldTarget`).
@MainActor
final class ServedModelMismatchTests: XCTestCase {

    private var configuration: StoreConfiguration!
    private var storage: InMemoryConfigurationStorage!

    override func setUp() async throws {
        try await super.setUp()
        storage = InMemoryConfigurationStorage()
        configuration = StoreConfiguration(storage: storage)
    }

    override func tearDown() async throws {
        configuration = nil
        storage = nil
        try await super.tearDown()
    }

    private static let servedName = "unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M"

    private func served(_ names: [String] = [servedName]) throws -> ServedModel {
        try XCTUnwrap(ServedModel(names: names, contextLength: 131_072))
    }

    // MARK: - The table

    /// Configured blank, one model served: no model was chosen, and the row says which one is.
    func testBlankConfiguredName_namesTheServedModel() throws {
        for blank in ["", "   "] {
            let notice = try XCTUnwrap(ServedModelMismatch.notice(
                provider: .splash, configuredModel: blank, served: try served()))
            XCTAssertEqual(notice.message, "No model is selected. Splash serves '\(Self.servedName)'.")
            XCTAssertEqual(notice.actionTitle, "Use this model")
            XCTAssertEqual(notice.suggestedModel, Self.servedName)
        }
    }

    /// A configured name the server does not serve: the routine state after a restart with
    /// another model.
    func testConfiguredNameNotServed_saysWhatIsServedNow() throws {
        let notice = try XCTUnwrap(ServedModelMismatch.notice(
            provider: .splash, configuredModel: "prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0",
            served: try served()))
        XCTAssertEqual(notice.message, "Splash serves '\(Self.servedName)' now.")
        XCTAssertEqual(notice.actionTitle, "Use this model")
    }

    /// The name is shown ONCE — in the sentence — and the action is a short fixed label whose
    /// tooltip says what is written and where. A real name is ~40–70 characters, and a pill that
    /// repeated it ("Use unsloth/Qwen3.6-…") squeezed the sentence beside it to four lines.
    /// RED: put the name back into `actionTitle` → the first assertion fails.
    func testTheActionIsAShortFixedLabel_andItsHelpSaysWhatIsWrittenWhere() throws {
        let long = "mlx-community/Qwen3-Coder-480B-A35B-Instruct-GGUF:UD-Q4_K_XL-00001-of-00006"
        for name in [Self.servedName, long, "local"] {
            let notice = try XCTUnwrap(ServedModelMismatch.notice(
                provider: .splash, configuredModel: "old", served: try served([name])))
            XCTAssertEqual(notice.actionTitle, "Use this model")
            XCTAssertFalse(notice.actionTitle.contains(name))
            XCTAssertEqual(notice.actionHelp, "Set the model field above to '\(name)'.")
            XCTAssertEqual(notice.message.components(separatedBy: name).count - 1, 1, "named once: \(notice.message)")
            XCTAssertEqual(notice.message, notice.lead + "'\(name)'" + notice.tail)
        }
    }

    /// The served name, or one of its aliases, is no mismatch at all.
    /// RED: compare with `suggestedName` only → a slot configured under the alias shows a row.
    func testServedNameOrAlias_isNoNotice() throws {
        let model = try served(["org/model:Q4", "local"])
        XCTAssertNil(ServedModelMismatch.notice(provider: .splash, configuredModel: "org/model:Q4", served: model))
        XCTAssertNil(ServedModelMismatch.notice(provider: .splash, configuredModel: "local", served: model))
    }

    /// A configured name with stray whitespace is what the request sends, and the server refuses
    /// it — so the row offers the fix rather than staying silent over a step that will fail.
    /// RED: trim in `ServedModel.answers` → no row for `' local '`, which Splash answers 404.
    func testANameWithStrayWhitespace_isANotice() throws {
        let model = try served(["org/model:Q4", "local"])
        let notice = try XCTUnwrap(ServedModelMismatch.notice(
            provider: .splash, configuredModel: " local ", served: model))
        XCTAssertEqual(notice.suggestedModel, "org/model:Q4")
    }

    /// Unknown listing, or no answer: never a notice built from absence of data — a stopped
    /// server says nothing about what it serves.
    func testUnknownListing_isNoNotice() {
        XCTAssertNil(ServedModelMismatch.notice(provider: .splash, configuredModel: "m", served: nil))
        XCTAssertNil(ServedModelMismatch.notice(provider: .splash, configuredModel: "", served: nil))
    }

    /// A provider whose request names the model has no "served model" to mismatch, whatever a
    /// listing says. RED: drop the `modelChosenByServer` guard → an LM Studio slot naming one of
    /// many models is told "LM Studio serves 'X' now".
    func testProviderThatNamesTheModel_isNoNotice_whateverTheListing() throws {
        for provider in [LLMProvider.lmStudio, .ollama] {
            XCTAssertNil(ServedModelMismatch.notice(provider: provider, configuredModel: "other", served: try served()))
            XCTAssertNil(ServedModelMismatch.notice(provider: provider, configuredModel: "", served: try served()))
        }
    }

    /// Several names, none configured: the row names the model's OWN name, the first in the
    /// server's order — never an alias over it (`ServedModel.suggestedName`).
    func testSeveralNamesNoneMatching_namesTheFirstOwnName() throws {
        let body = #"{"data":[{"id":"local","owned_by":"splash","root":"org/a"},{"id":"org/a","owned_by":"splash"},{"id":"org/b","owned_by":"splash"}]}"#
        let model = try XCTUnwrap(LLMProvider.splash.servedModel(fromProbeBody: Data(body.utf8)))
        let notice = try XCTUnwrap(ServedModelMismatch.notice(provider: .splash, configuredModel: "stale", served: model))
        XCTAssertEqual(notice.suggestedModel, "org/a")
        XCTAssertEqual(notice.message, "Splash serves 'org/a' now.")
    }

    // MARK: - The action, on each slot

    /// Settings → LLM: the global model name becomes the served one; the address, the provider
    /// and the persisted value follow from the slot's own setter, and nothing else moves.
    func testUse_onTheGlobalSlot_writesTheModelNameAndNothingElse() throws {
        configuration.llmProvider = .splash
        configuration.llmBaseURLString = "http://127.0.0.1:8000"
        configuration.llmModelName = "org/old:Q4"
        configuration.visionModelName = "vision-m"
        let generation = configuration.llmEndpointGeneration
        let notice = try XCTUnwrap(ServedModelMismatch.notice(
            provider: .splash, configuredModel: configuration.llmModelName, served: try served()))

        notice.apply(to: &configuration.llmModelName)

        XCTAssertEqual(configuration.llmModelName, Self.servedName)
        XCTAssertEqual(configuration.llmProvider, .splash)
        XCTAssertEqual(configuration.llmBaseURLString, "http://127.0.0.1:8000")
        XCTAssertEqual(configuration.visionModelName, "vision-m")
        XCTAssertEqual(configuration.llmEndpointGeneration, generation, "no endpoint commit is announced")
        let reloaded = StoreConfiguration(storage: storage)
        XCTAssertEqual(reloaded.llmModelName, Self.servedName, "written through the slot's own setter")
    }

    /// A role's LLM tab: the override's model field becomes the served one, and the override
    /// built at save time carries it beside the address and provider the draft already had.
    func testUse_onTheRoleOverrideSlot_writesTheOverridesModelNameAndNothingElse() throws {
        var state = RoleEditorState()
        state.llmBaseURL = "http://127.0.0.1:8000"
        state.llmProviderOverride = .splash
        state.llmModelName = "org/old:Q4"
        let notice = try XCTUnwrap(ServedModelMismatch.notice(
            provider: .splash, configuredModel: state.llmModelName, served: try served()))

        notice.apply(to: &state.llmModelName)

        let role = state.provisionalDefinition(mode: .create)
        XCTAssertEqual(role.llmOverride, LLMOverride(
            baseURLString: "http://127.0.0.1:8000", modelName: Self.servedName, provider: .splash))
    }

    // MARK: - Which role-editor drafts have a slot of their own

    /// No override at all: the role runs on Settings → LLM and shows nothing here — a "Use"
    /// would CREATE an override the person never made. RED: always return a slot → a row appears
    /// in every role's LLM tab and its action silently pins the role to one model.
    func testOverrideSlot_noOverride_isNil() {
        XCTAssertNil(RoleEditorState().overrideModelSlot(
            globalProvider: .splash, globalBaseURL: "http://127.0.0.1:8000", globalModel: "org/old:Q4"))
        var whitespace = RoleEditorState()
        whitespace.llmBaseURL = "  "
        whitespace.llmModelName = " "
        XCTAssertNil(whitespace.overrideModelSlot(
            globalProvider: .splash, globalBaseURL: "http://127.0.0.1:8000", globalModel: "m"))
    }

    /// Each field the draft leaves empty inherits the global one, as a step resolves it.
    func testOverrideSlot_inheritsEveryFieldTheDraftLeavesEmpty() {
        var urlOnly = RoleEditorState()
        urlOnly.llmBaseURL = " http://splash:8000 "
        XCTAssertEqual(
            urlOnly.overrideModelSlot(globalProvider: .lmStudio, globalBaseURL: "http://g:1234", globalModel: "global-m"),
            ModelFieldTarget(provider: .lmStudio, baseURL: "http://splash:8000", model: "global-m"))

        var providerOnly = RoleEditorState()
        providerOnly.llmProviderOverride = .splash
        XCTAssertEqual(
            providerOnly.overrideModelSlot(globalProvider: .lmStudio, globalBaseURL: "http://g:1234", globalModel: "global-m"),
            ModelFieldTarget(provider: .splash, baseURL: "http://g:1234", model: "global-m"))

        var modelOnly = RoleEditorState()
        modelOnly.llmModelName = "role-m"
        XCTAssertEqual(
            modelOnly.overrideModelSlot(globalProvider: .splash, globalBaseURL: "http://g:8000", globalModel: "global-m"),
            ModelFieldTarget(provider: .splash, baseURL: "http://g:8000", model: "role-m"))
    }

    /// The slot carries the model as the override saves it and the request sends it — untrimmed —
    /// so the row compares the same bytes the server will see.
    /// RED: trim the draft's model → `' local '` reads as served, no row appears, and the step
    /// fails on Splash's 404.
    func testOverrideSlot_carriesTheModelAsItIsSent() {
        var padded = RoleEditorState()
        padded.llmModelName = " local "
        XCTAssertEqual(
            padded.overrideModelSlot(globalProvider: .splash, globalBaseURL: "http://g:8000", globalModel: "global-m")?.model,
            " local ")
        XCTAssertEqual(padded.draftLLMOverride?.modelName, " local ", "the premise: saved as typed")
    }

    // MARK: - The other slots that show the row (DEBTS D-B43)

    private static let global = LLMConfig(
        provider: .splash, baseURLString: "http://127.0.0.1:8000", modelName: "global-m")

    /// Vision: the action writes the Vision model and nothing else — not its address or provider,
    /// not the global slot — and persists through the slot's own setter.
    func testUse_onTheVisionSlot_writesTheVisionModelAndNothingElse() throws {
        configuration.llmProvider = .splash
        configuration.llmBaseURLString = "http://127.0.0.1:8000"
        configuration.llmModelName = "global-m"
        configuration.visionEnabled = true
        configuration.visionBaseURLString = "http://127.0.0.1:8001"
        configuration.visionModelName = "vision-old"
        let target = try XCTUnwrap(configuration.visionModelFieldTarget)
        let notice = try XCTUnwrap(ServedModelMismatch.notice(
            provider: target.provider, configuredModel: target.model, served: try served()))

        notice.apply(to: &configuration.visionModelName)

        XCTAssertEqual(configuration.visionModelName, Self.servedName)
        XCTAssertEqual(configuration.visionBaseURLString, "http://127.0.0.1:8001")
        XCTAssertNil(configuration.visionProvider)
        XCTAssertEqual(configuration.llmModelName, "global-m")
        XCTAssertEqual(StoreConfiguration(storage: storage).visionModelName, Self.servedName)
    }

    /// The Vision target is what `analyze_image` sends — while Vision is on and names something of
    /// its own. RED: drop the `namesItsOwn` guard → a Vision slot that inherits everything gets a
    /// row whose action gives it a model the person never chose.
    func testVisionTarget_isWhatTheVisionRequestSends_onlyWhileItNamesSomething() throws {
        configuration.llmProvider = .splash
        configuration.llmBaseURLString = "http://127.0.0.1:8000"
        configuration.llmModelName = "global-m"
        configuration.visionEnabled = true
        configuration.visionModelName = ""
        XCTAssertNil(configuration.visionModelFieldTarget, "inherits everything: the global row speaks for it")

        configuration.visionBaseURLString = " http://127.0.0.1:8001 "
        XCTAssertEqual(
            configuration.visionModelFieldTarget,
            ModelFieldTarget(provider: .splash, baseURL: "http://127.0.0.1:8001", model: "global-m"),
            "an address of its own, the model inherited — as `visionLLMConfig` resolves it")

        configuration.visionModelName = " vision-m "
        XCTAssertEqual(configuration.visionModelFieldTarget?.model, "vision-m", "the Vision request trims")

        configuration.visionEnabled = false
        XCTAssertNil(configuration.visionModelFieldTarget, "Vision off sends nothing")
    }

    /// Team generation and the judges: the action writes the slot's model through its own writer
    /// (`writeOverride`) — its address and provider stay, and no other slot moves.
    func testUse_onAnOverrideSlot_writesThatSlotsModelAndNothingElse() throws {
        let slots: [ReferenceWritableKeyPath<StoreConfiguration, LLMOverride?>] = [
            \.teamGenLLMOverride, \.bashJudgeLLMOverride, \.computerUseJudgeLLMOverride, \.mcpJudgeLLMOverride,
        ]
        let config: StoreConfiguration = configuration
        for slot in slots {
            for other in slots { config[keyPath: other] = nil }
            config[keyPath: slot] = LLMOverride(
                baseURLString: "http://127.0.0.1:8000", modelName: "org/old:Q4", provider: .splash)
            let notice = try XCTUnwrap(ServedModelMismatch.notice(
                provider: .splash, configuredModel: "org/old:Q4", served: try served()))

            config.useServedModel(notice, inOverride: slot)

            XCTAssertEqual(config[keyPath: slot], LLMOverride(
                baseURLString: "http://127.0.0.1:8000", modelName: Self.servedName, provider: .splash), "\(slot)")
            for other in slots where other != slot {
                XCTAssertNil(config[keyPath: other], "\(other) moved with \(slot)")
            }
        }
    }

    /// A slot with no override yet: the action creates one naming only the model — the slot's
    /// own writer decides that, as it does for a model picked in its field.
    func testUse_onAnEmptyOverrideSlot_writesOnlyTheModel() throws {
        configuration.teamGenLLMOverride = nil
        let notice = try XCTUnwrap(ServedModelMismatch.notice(
            provider: .splash, configuredModel: "", served: try served()))
        configuration.useServedModel(notice, inOverride: \.teamGenLLMOverride)
        XCTAssertEqual(configuration.teamGenLLMOverride, LLMOverride(modelName: Self.servedName))
    }

    /// Team generation inherits the GLOBAL slot for every field it leaves empty — exactly as the
    /// request resolves it (`buildEffectiveConfig`, which does not trim the model).
    func testInheritingGlobalTarget_resolvesAsTheRequestDoes() {
        XCTAssertNil(ModelFieldTarget.inheritingGlobal(nil, global: Self.global))
        XCTAssertNil(ModelFieldTarget.inheritingGlobal(LLMOverride(), global: Self.global))
        XCTAssertEqual(
            ModelFieldTarget.inheritingGlobal(LLMOverride(baseURLString: "http://splash:8000"), global: Self.global),
            ModelFieldTarget(provider: .splash, baseURL: "http://splash:8000", model: "global-m"))
        XCTAssertEqual(
            ModelFieldTarget.inheritingGlobal(LLMOverride(modelName: " local "), global: Self.global)?.model,
            " local ", "sent as stored")
        XCTAssertEqual(
            ModelFieldTarget.inheritingGlobal(LLMOverride(provider: .ollama), global: Self.global)?.provider,
            .ollama)
    }

    /// A judge inherits the CALLING role's config, which a settings screen cannot know: a target
    /// only when the judge names its own model, on its own address or the global one.
    /// RED: resolve a judge like team generation → a URL-only judge override compares the GLOBAL
    /// model, which is not the one its calls send whenever the calling role has its own.
    func testJudgeTarget_onlyWhenTheJudgeNamesItsOwnModel() {
        XCTAssertNil(ModelFieldTarget.judge(nil, global: Self.global))
        XCTAssertNil(ModelFieldTarget.judge(LLMOverride(baseURLString: "http://splash:8000"), global: Self.global))
        XCTAssertNil(ModelFieldTarget.judge(LLMOverride(modelName: "   "), global: Self.global))
        XCTAssertEqual(
            ModelFieldTarget.judge(LLMOverride(modelName: " judge-m "), global: Self.global),
            ModelFieldTarget(provider: .splash, baseURL: "http://127.0.0.1:8000", model: "judge-m"),
            "the judge's request trims (`JudgeConfig.applying`)")
        XCTAssertEqual(
            ModelFieldTarget.judge(
                LLMOverride(baseURLString: "http://other:8000", modelName: "judge-m", provider: .splash),
                global: LLMConfig(provider: .ollama, baseURLString: "http://g:11434", modelName: "g")),
            ModelFieldTarget(provider: .splash, baseURL: "http://other:8000", model: "judge-m"))
        XCTAssertEqual(LLMOverrideInheritance.callingRole.target(of: LLMOverride(modelName: "j"), global: Self.global)?.model, "j")
        XCTAssertNil(LLMOverrideInheritance.callingRole.target(of: LLMOverride(baseURLString: "http://x:1"), global: Self.global))
        XCTAssertNotNil(LLMOverrideInheritance.global.target(of: LLMOverride(baseURLString: "http://x:1"), global: Self.global))
    }

    /// An override a newer build wrote with a provider this build does not know overrides nothing
    /// here — its slot runs on the global config — so it has no target and shows no row.
    func testAnOverrideKeptForANewerBuild_hasNoTarget() throws {
        let kept = try JSONDecoder().decode(
            LLMOverride.self,
            from: Data(#"{"provider":"mlx-server","baseURLString":"http://x:8080","modelName":"m"}"#.utf8))
        XCTAssertNotNil(kept.unreadable, "anti-vacuum: the fixture is a kept override")
        XCTAssertNil(ModelFieldTarget.inheritingGlobal(kept, global: Self.global))
        XCTAssertNil(ModelFieldTarget.judge(kept, global: Self.global))
    }

    /// The address is trimmed for the lookup; the catalog and the monitor key by it.
    func testTarget_trimsTheAddress_neverTheModel() {
        let target = ModelFieldTarget(provider: .splash, baseURL: "  http://a:8000 \n", model: " m ")
        XCTAssertEqual(target.baseURL, "http://a:8000")
        XCTAssertEqual(target.model, " m ")
    }

    // MARK: - Which reading a row takes

    /// The polled server went silent (or was restarted with another model): the monitor reads
    /// nothing, and an older catalog reading of the same address must not stand in — it offers
    /// a model the server no longer serves while the pill says offline.
    ///
    /// RED: return `monitor ?? catalog` from `reading` → the stale catalog reading is returned.
    func testThePolledServer_takesTheMonitorsReadingOnly_evenWhenItIsNothing() throws {
        let stale = try XCTUnwrap(ServedModel(names: ["org/y:Q4"], contextLength: 131_072))
        let fresh = try XCTUnwrap(ServedModel(names: ["org/z:Q4"], contextLength: 131_072))
        XCTAssertNil(ServedModelMismatch.reading(monitorPolls: true, monitor: nil, catalog: stale))
        XCTAssertEqual(ServedModelMismatch.reading(monitorPolls: true, monitor: fresh, catalog: stale), fresh)
    }

    /// Every other server is the catalog's: the monitor holds no reading about it at all.
    func testAnUnpolledServer_takesTheCatalogsReading() throws {
        let catalog = try XCTUnwrap(ServedModel(names: ["org/y:Q4"], contextLength: 131_072))
        let other = try XCTUnwrap(ServedModel(names: ["org/z:Q4"], contextLength: 131_072))
        XCTAssertEqual(ServedModelMismatch.reading(monitorPolls: false, monitor: nil, catalog: catalog), catalog)
        XCTAssertEqual(ServedModelMismatch.reading(monitorPolls: false, monitor: other, catalog: catalog), catalog)
        XCTAssertNil(ServedModelMismatch.reading(monitorPolls: false, monitor: nil, catalog: nil))
    }
}

