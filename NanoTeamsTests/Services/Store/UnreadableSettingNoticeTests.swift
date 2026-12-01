import SwiftUI
import XCTest

@testable import NanoTeams

/// The one line every settings surface shows while the slot it edits keeps a setting a NEWER
/// build wrote with a provider this build does not know (DEBTS D-B41) — the text, and the reading
/// each surface takes it from. `warpdrive` stands in for the newer build's provider, since this
/// build knows every real one.
@MainActor
final class UnreadableSettingNoticeTests: XCTestCase {

    private var storage: InMemoryConfigurationStorage!

    override func setUp() async throws {
        try await super.setUp()
        storage = InMemoryConfigurationStorage()
    }

    override func tearDown() async throws {
        storage = nil
        try await super.tearDown()
    }

    private typealias Keys = StoreConfiguration.Keys

    // MARK: - The text

    /// What it says: a newer version stored it, for which provider, that it is kept and not
    /// used, and that a change here replaces it.
    func testTheLine_namesTheProvider_andWhatAChangeDoes() {
        XCTAssertEqual(
            UnreadableSettingNotice.text(keptProvider: "warpdrive"),
            "A newer version of NanoTeams saved this setting for 'warpdrive', a provider this version "
                + "does not know. This version keeps it but does not use it; any change here replaces it.")
    }

    /// Nothing kept — no line. A provider this build KNOWS — no line either: a stored value that
    /// failed to read for another reason is damage, not a newer build's setting.
    /// RED: drop the `LLMProvider(rawValue:) == nil` guard → "a newer version … for 'splash'".
    func testNoLine_whenNothingIsKept_orTheProviderIsOneThisBuildKnows() {
        XCTAssertNil(UnreadableSettingNotice.text(keptProvider: nil))
        for known in LLMProvider.allCases {
            XCTAssertNil(UnreadableSettingNotice.text(keptProvider: known.rawValue), known.rawValue)
        }
    }

    /// A stored value that is not an identifier — blank, a sentence, overlong, carrying a line
    /// break — is still a provider this build does not know, but quoting it would turn the one
    /// line into its text. The line then names no provider.
    func testAValueThatIsNotAnIdentifier_isNotQuoted() {
        let unnamed = "A newer version of NanoTeams saved this setting for a provider this version does "
            + "not know. This version keeps it but does not use it; any change here replaces it."
        for value in ["", "   ", "warp drive", "x\ny", String(repeating: "a", count: 33), "‮evil"] {
            XCTAssertEqual(UnreadableSettingNotice.text(keptProvider: value), unnamed, value.debugDescription)
        }
        XCTAssertEqual(
            UnreadableSettingNotice.text(keptProvider: String(repeating: "a", count: 32))?
                .contains("'\(String(repeating: "a", count: 32))'"),
            true, "the boundary: 32 characters are named")
        XCTAssertEqual(
            UnreadableSettingNotice.text(keptProvider: " warp-2.0_x ")?.contains("'warp-2.0_x'"),
            true, "trimmed, then named")
    }

    // MARK: - The readings each surface takes

    /// Settings → LLM reads the global slot's kept provider; a change commits the slot, and the
    /// line goes with it.
    func testTheGlobalSlot_carriesTheKeptProvider_untilAChange() {
        storage.set("warpdrive", forKey: Keys.llmProvider)
        storage.set("http://127.0.0.1:9999", forKey: Keys.llmBaseURL)
        let config = StoreConfiguration(storage: storage)
        XCTAssertNotNil(UnreadableSettingNotice.text(keptProvider: config.unreadableGlobalSlot?.providerRawValue))

        config.llmModelName = "picked"
        XCTAssertNil(UnreadableSettingNotice.text(keptProvider: config.unreadableGlobalSlot?.providerRawValue))
    }

    /// The Vision card reads the Vision slot's kept provider; the toggle is a change too.
    func testTheVisionSlot_carriesTheKeptProvider_untilAChange() {
        storage.set("warpdrive", forKey: Keys.visionProvider)
        storage.set("http://127.0.0.1:9999", forKey: Keys.visionBaseURL)
        let config = StoreConfiguration(storage: storage)
        XCTAssertEqual(config.unreadableVisionSlot?.providerRawValue, "warpdrive")

        config.visionModelName = "v"
        XCTAssertNil(config.unreadableVisionSlot)
    }

    /// The benchmark screen reads the kept target field by field: its provider for the line, its
    /// address for the port reservation — one of the wrong type does not cost the others.
    /// RED: decode the three fields as one strict struct → a target whose `modelName` is a number
    /// loses its address too, and its port is no longer reserved.
    func testTheBenchmarkTarget_isReadFieldByField() {
        storage.set(
            Data(#"{"provider":"warpdrive","baseURLString":"http://127.0.0.1:9999","modelName":7}"#.utf8),
            forKey: Keys.benchmarkTarget)
        let config = StoreConfiguration(storage: storage)

        XCTAssertEqual(config.unreadableBenchmarkTarget, StoreConfiguration.UnreadableProviderSlot(
            providerRawValue: "warpdrive", baseURLString: "http://127.0.0.1:9999", modelName: nil))
        XCTAssertEqual(config.unreadableBenchmarkTargetBaseURLString, "http://127.0.0.1:9999")
        XCTAssertNotNil(UnreadableSettingNotice.text(
            keptProvider: config.unreadableBenchmarkTarget?.providerRawValue))

        config.benchmarkTarget = BenchmarkTarget(provider: .ollama, baseURLString: "http://o:11434", modelName: "m")
        XCTAssertNil(config.unreadableBenchmarkTarget, "a pick replaces it")
    }

    /// A stored target with no provider at all is damage, not a newer build's setting: no line —
    /// but its address is still read, since whatever wrote it may send prompts there.
    func testABenchmarkTargetWithNoProvider_hasNoLine_butItsAddressIsRead() {
        storage.set(Data(#"{"baseURLString":"http://127.0.0.1:9999"}"#.utf8), forKey: Keys.benchmarkTarget)
        let config = StoreConfiguration(storage: storage)
        XCTAssertNil(config.unreadableBenchmarkTarget)
        XCTAssertEqual(config.unreadableBenchmarkTargetBaseURLString, "http://127.0.0.1:9999")
    }

    /// A stored target that is not even an object yields no reading — and no line.
    func testABenchmarkTargetThatIsNotAnObject_yieldsNothing() {
        storage.set(Data("not json".utf8), forKey: Keys.benchmarkTarget)
        let config = StoreConfiguration(storage: storage)
        XCTAssertNil(config.unreadableBenchmarkTarget)
        XCTAssertNil(config.unreadableBenchmarkTargetBaseURLString)
    }

    /// A stored target whose provider this build knows but which failed to decode otherwise is
    /// damage: read for its address, but the line says nothing about a newer version.
    func testABenchmarkTargetOnAKnownProvider_isNoNewerBuildsSetting() {
        storage.set(Data(#"{"provider":"ollama","baseURLString":"http://o:11434"}"#.utf8), forKey: Keys.benchmarkTarget)
        let config = StoreConfiguration(storage: storage)
        XCTAssertEqual(config.unreadableBenchmarkTarget?.providerRawValue, "ollama")
        XCTAssertNil(UnreadableSettingNotice.text(keptProvider: config.unreadableBenchmarkTarget?.providerRawValue))
    }

    /// A role's LLM tab reads the kept override through the drafts: the line shows while they are
    /// empty, and goes the moment one is filled — exactly when the save would replace it.
    func testARolesKeptOverride_showsWhileTheDraftsAreEmpty() throws {
        let kept = try JSONDecoder().decode(
            LLMOverride.self,
            from: Data(#"{"provider":"warpdrive","baseURLString":"http://x:8080","modelName":"m"}"#.utf8))
        var role = TeamRoleDefinition(
            id: "r", name: "R", prompt: "", toolIDs: [],
            usePlanningPhase: false, dependencies: RoleDependencies())
        role.llmOverride = kept
        var state = RoleEditorState.loaded(from: role)
        XCTAssertEqual(state.draftLLMOverride?.unreadable?.provider, "warpdrive")

        state.llmModelName = "picked"
        XCTAssertNil(state.draftLLMOverride?.unreadable, "a filled draft replaces it")
    }

    /// A judge or team-generation slot reads its own override's kept provider; writing any field
    /// through the slot's writer replaces it.
    func testAnOverrideSlotsKeptValue_goesOnTheFirstWrite() throws {
        let kept = try JSONDecoder().decode(
            LLMOverride.self, from: Data(#"{"provider":"warpdrive","modelName":"m"}"#.utf8))
        let config = StoreConfiguration(storage: storage)
        config.teamGenLLMOverride = kept
        XCTAssertEqual(config.teamGenLLMOverride?.unreadable?.provider, "warpdrive")

        config.writeOverride(\.teamGenLLMOverride, \.baseURLString, "http://g:1234")
        XCTAssertNil(config.teamGenLLMOverride?.unreadable)
    }

    // MARK: - The screen's own echo is not a change

    /// SwiftUI's URL field pushes its unchanged text back through its binding when it appears
    /// (rendered 2026-11-30: one write on first render), and every slot that keeps a newer
    /// build's setting reads any write as the person's change — so the field writes only a value
    /// that differs, and merely OPENING the screen replaces nothing.
    /// RED: hand the `TextField` `$text` directly → the echo below reaches the slot and the kept
    /// setting is gone.
    func testTheURLField_writesOnlyAChange_soAnEchoKeepsTheKeptSlot() throws {
        storage.set("warpdrive", forKey: Keys.visionProvider)
        storage.set("http://127.0.0.1:9999", forKey: Keys.visionBaseURL)
        let config = StoreConfiguration(storage: storage)
        let slot = Binding(get: { config.visionBaseURLString }, set: { config.visionBaseURLString = $0 })
        let field = LLMElevatedTextField.changesOnly(of: slot)

        field.wrappedValue = config.visionBaseURLString

        XCTAssertNotNil(config.unreadableVisionSlot, "the echo is not a change")
        XCTAssertEqual(storage.string(forKey: Keys.visionProvider), "warpdrive")
        XCTAssertEqual(storage.string(forKey: Keys.visionBaseURL), "http://127.0.0.1:9999")

        field.wrappedValue = "http://127.0.0.1:2040"
        XCTAssertNil(config.unreadableVisionSlot, "a typed address is the person's change")
        XCTAssertEqual(config.visionBaseURLString, "http://127.0.0.1:2040")
    }

    /// The same filter on an override slot: an empty field's echo writes nothing, so the kept
    /// override survives; the slot's own semantics are unchanged — any real write replaces it.
    func testTheURLField_onAKeptOverride_writesNothingForAnEcho() throws {
        let kept = try JSONDecoder().decode(
            LLMOverride.self, from: Data(#"{"provider":"warpdrive","modelName":"m"}"#.utf8))
        let config = StoreConfiguration(storage: storage)
        config.bashJudgeLLMOverride = kept
        var writes = 0
        let slot = Binding<String>(
            get: { config.bashJudgeLLMOverride?.baseURLString ?? "" },
            set: { writes += 1; config.writeOverride(\.bashJudgeLLMOverride, \.baseURLString, $0.isEmpty ? nil : $0) })
        let field = LLMElevatedTextField.changesOnly(of: slot)

        field.wrappedValue = ""
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(config.bashJudgeLLMOverride?.unreadable?.provider, "warpdrive")

        field.wrappedValue = "http://127.0.0.1:8000"
        XCTAssertEqual(writes, 1)
        XCTAssertNil(config.bashJudgeLLMOverride?.unreadable)
    }
}
