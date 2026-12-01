import XCTest

@testable import NanoTeams

/// A role's LLM override across a trip to the released 2.0.0 and back (DEBTS Q-20). 2.0.0 reads
/// and REWRITES `teams.json` — any team edit, and the open that reconciles a newer folder — and
/// its rewrite drops a provider it does not know while keeping the address beside it
/// (`Release200.rewriteTeamsJSON`, built from the `52e4397a` source).
///
/// The promise: an override naming a provider 2.0.0 does not know lives in
/// `teams.newer-providers.json`, a file 2.0.0 never opens; `teams.json` keeps, for that role, the
/// override 2.0.0 last had (or none); back here, the role is on Splash as it was left.
final class TeamsOlderReleaseRoundTripTests: XCTestCase {

    private var sut: NTMSRepository!
    private var tempDir: URL!
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        root = tempDir.appendingPathComponent("proj", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        sut = NTMSRepository()
        _ = try sut.openOrCreateWorkFolder(at: root)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? fm.removeItem(at: tempDir) }
        sut = nil
        tempDir = nil
        root = nil
        try super.tearDownWithError()
    }

    private var paths: NTMSPaths { NTMSPaths(workFolderRoot: root) }

    private let splash = LLMOverride(
        baseURLString: "http://127.0.0.1:8000", modelName: "mlx-community/Qwen3-30B", provider: .splash)
    private let ollama = LLMOverride(baseURLString: "http://10.0.0.5:11434", modelName: "qwen3:8b", provider: .ollama)

    /// A non-Supervisor role of the first team, as the folder holds it.
    private func someRole() throws -> (teamID: NTMSID, roleID: String) {
        let team = try XCTUnwrap(sut.openOrCreateWorkFolder(at: root).projection.teams.first)
        let role = try XCTUnwrap(team.roles.first { !$0.isSupervisor })
        return (team.id, role.id)
    }

    private func setOverride(_ override: LLMOverride?, _ at: (teamID: NTMSID, roleID: String)) throws {
        _ = try sut.updateTeams(at: root, activeTask: nil) { teams in
            guard let t = teams.firstIndex(where: { $0.id == at.teamID }),
                  let r = teams[t].roles.firstIndex(where: { $0.id == at.roleID }) else { return }
            teams[t].roles[r].llmOverride = override
        }
    }

    private func overrideAfterOpening(_ at: (teamID: NTMSID, roleID: String)) throws -> LLMOverride? {
        try sut.openOrCreateWorkFolder(at: root).projection.teams
            .first { $0.id == at.teamID }?.roles.first { $0.id == at.roleID }?.llmOverride
    }

    private func teamsJSON() throws -> Data { try Data(contentsOf: paths.teamsJSON) }

    /// 2.0.0 writing `teams.json`.
    private func run200Rewrite() throws {
        try Release200.rewriteTeamsJSON(teamsJSON()).write(to: paths.teamsJSON)
    }

    // MARK: - Through 2.0.0

    /// RED (before 2026-11-30): `teams.json` held the Splash override; 2.0.0 read it as its global
    /// provider at Splash's address, and its first rewrite dropped the provider for good.
    func testASplashRoleOverride_isInvisibleTo200_andSurvivesItsRewrite() throws {
        let role = try someRole()
        try setOverride(ollama, role)
        try setOverride(splash, role)

        XCTAssertEqual(
            try Release200.roleOverride(inTeamsJSON: teamsJSON(), teamID: role.teamID, roleID: role.roleID),
            .init(baseURLString: "http://10.0.0.5:11434", modelName: "qwen3:8b", provider: .ollama),
            "2.0.0 reads the override it last had")

        try run200Rewrite()

        XCTAssertEqual(try overrideAfterOpening(role), splash)
    }

    /// A role that had no override in 2.0.0 has none there: 2.0.0 runs it on its own global slot.
    func testASplashOverrideOnARoleWithout200Override_leavesItInheriting() throws {
        let role = try someRole()
        try setOverride(splash, role)

        XCTAssertNil(try Release200.roleOverride(inTeamsJSON: teamsJSON(), teamID: role.teamID, roleID: role.roleID))
        try run200Rewrite()
        XCTAssertEqual(try overrideAfterOpening(role), splash)
    }

    /// Each build keeps its own value for the role: an edit in 2.0.0 stays 2.0.0's, and this
    /// build's next write of `teams.json` — for anything — keeps it there.
    func testA200RoleEdit_staysWith200_andSplashStaysHere() throws {
        let role = try someRole()
        try setOverride(splash, role)
        let its = Release200.Override(baseURLString: "http://10.0.0.9:1234", modelName: "m", provider: .lmStudio)
        try Release200.setRoleOverride(its, inTeamsJSON: teamsJSON(), teamID: role.teamID, roleID: role.roleID)
            .write(to: paths.teamsJSON)

        XCTAssertEqual(try overrideAfterOpening(role), splash)

        _ = try sut.updateTeams(at: root, activeTask: nil) { teams in teams[0].name = "Renamed" }
        XCTAssertEqual(try Release200.roleOverride(inTeamsJSON: teamsJSON(), teamID: role.teamID, roleID: role.roleID), its)
        XCTAssertEqual(try overrideAfterOpening(role), splash)
    }

    /// Setting the role here to a provider 2.0.0 knows — or to none — ends the split.
    func testAnOverride200Decodes_endsTheSplit() throws {
        let role = try someRole()
        try setOverride(splash, role)
        try setOverride(ollama, role)

        XCTAssertFalse(fm.fileExists(atPath: paths.teamsNewerProvidersJSON.path), "no override left for the side file")
        XCTAssertEqual(
            try Release200.roleOverride(inTeamsJSON: teamsJSON(), teamID: role.teamID, roleID: role.roleID)?.provider,
            .ollama)

        try setOverride(splash, role)
        try setOverride(nil, role)
        XCTAssertNil(try Release200.roleOverride(inTeamsJSON: teamsJSON(), teamID: role.teamID, roleID: role.roleID))
        XCTAssertNil(try overrideAfterOpening(role))
    }

    // MARK: - Upgrading, and the edges

    /// A folder from 2.0.0 opens exactly as it was, and no side file appears for it.
    func testA200Folder_opensAsItWas_andGrowsNoSideFile() throws {
        let role = try someRole()
        try setOverride(ollama, role)
        let before = try teamsJSON()

        XCTAssertEqual(try overrideAfterOpening(role), ollama)
        XCTAssertEqual(try teamsJSON(), before)
        XCTAssertFalse(fm.fileExists(atPath: paths.teamsNewerProvidersJSON.path))
    }

    /// A role 2.0.0 deleted takes its Splash override with it: nothing is applied to a role that
    /// is not there, and the next write here drops the entry.
    func testARoleDeletedIn200_dropsItsSideEntry() throws {
        let role = try someRole()
        try setOverride(splash, role)
        var root200 = try XCTUnwrap(JSONSerialization.jsonObject(with: teamsJSON()) as? [String: Any])
        var teams = try XCTUnwrap(root200["teams"] as? [[String: Any]])
        let t = try XCTUnwrap(teams.firstIndex { ($0["id"] as? String) == role.teamID })
        teams[t]["roles"] = (teams[t]["roles"] as? [[String: Any]])?.filter { ($0["id"] as? String) != role.roleID }
        root200["teams"] = teams
        try JSONSerialization.data(withJSONObject: root200).write(to: paths.teamsJSON)

        XCTAssertNil(try overrideAfterOpening(role))
        _ = try sut.updateTeams(at: root, activeTask: nil) { teams in teams[0].name = "Renamed" }
        XCTAssertFalse(fm.fileExists(atPath: paths.teamsNewerProvidersJSON.path))
    }

    /// A build of this wave from before the split wrote `splash` into `teams.json`. It reads as
    /// Splash, and this build's next write moves it out — 2.0.0 then reads no override there.
    func testAnUnreleasedBuildsSplashInTeamsJSON_readsAsSplash_andTheNextWriteMovesIt() throws {
        let role = try someRole()
        var root200 = try XCTUnwrap(JSONSerialization.jsonObject(with: teamsJSON()) as? [String: Any])
        var teams = try XCTUnwrap(root200["teams"] as? [[String: Any]])
        let t = try XCTUnwrap(teams.firstIndex { ($0["id"] as? String) == role.teamID })
        var roles = try XCTUnwrap(teams[t]["roles"] as? [[String: Any]])
        let r = try XCTUnwrap(roles.firstIndex { ($0["id"] as? String) == role.roleID })
        roles[r]["llmOverride"] = ["baseURLString": "http://127.0.0.1:8000", "modelName": "m", "provider": "splash"]
        teams[t]["roles"] = roles
        root200["teams"] = teams
        try JSONSerialization.data(withJSONObject: root200).write(to: paths.teamsJSON)

        XCTAssertEqual(try overrideAfterOpening(role)?.provider, .splash)

        _ = try sut.updateTeams(at: root, activeTask: nil) { teams in teams[0].name = "Renamed" }

        XCTAssertNil(try Release200.roleOverride(inTeamsJSON: teamsJSON(), teamID: role.teamID, roleID: role.roleID))
        XCTAssertEqual(try overrideAfterOpening(role)?.provider, .splash)
    }

    /// A still newer build's override in the side file — a provider this build does not know —
    /// is applied as kept-unread (it overrides nothing) and written back whole.
    func testANewerBuildsSideEntry_isKeptUnread_andWrittenBack() throws {
        let role = try someRole()
        let entry = """
        {"schemaVersion":1,"overrides":[{"teamID":"\(role.teamID)","roleID":"\(role.roleID)",\
        "llmOverride":{"baseURLString":"http://127.0.0.1:9999","modelName":"w","provider":"warpdrive"}}]}
        """
        try Data(entry.utf8).write(to: paths.teamsNewerProvidersJSON)

        let kept = try XCTUnwrap(overrideAfterOpening(role))
        XCTAssertTrue(kept.overridesNothing)
        XCTAssertEqual(kept.unreadable?.provider, "warpdrive")

        _ = try sut.updateTeams(at: root, activeTask: nil) { teams in teams[0].name = "Renamed" }
        XCTAssertEqual(try overrideAfterOpening(role)?.unreadable?.provider, "warpdrive")
        XCTAssertNil(try Release200.roleOverride(inTeamsJSON: teamsJSON(), teamID: role.teamID, roleID: role.roleID))
    }

    /// A damaged side file costs only itself: `teams.json` opens as stored.
    func testADamagedSideFile_isIgnored() throws {
        let role = try someRole()
        try setOverride(ollama, role)
        try Data("not json".utf8).write(to: paths.teamsNewerProvidersJSON)

        XCTAssertEqual(try overrideAfterOpening(role), ollama)
    }

    // MARK: - The pure split and apply, at their edges

    private func teamsFile() throws -> TeamsFile {
        TeamsFile(teams: try sut.openOrCreateWorkFolder(at: root).projection.teams)
    }

    /// An empty side file applies nothing: the teams come back as given.
    func testAnEmptySideFile_appliesNothing() throws {
        let file = try teamsFile()
        let applied = NewerProviderRoleOverrides(overrides: []).applied(to: file)
        XCTAssertEqual(
            try JSONCoderFactory.makePersistenceEncoder().encode(applied),
            try JSONCoderFactory.makePersistenceEncoder().encode(file))
    }

    /// A side file holding two entries for one role (hand-edited, or two builds' writes) applies
    /// the LAST — never a crash on the duplicate key.
    func testTwoSideEntriesForOneRole_theLastApplies() throws {
        let role = try someRole()
        let later = LLMOverride(baseURLString: "http://127.0.0.1:8001", modelName: "m2", provider: .splash)
        let side = NewerProviderRoleOverrides(overrides: [
            .init(teamID: role.teamID, roleID: role.roleID, llmOverride: splash),
            .init(teamID: role.teamID, roleID: role.roleID, llmOverride: later),
        ])
        let applied = side.applied(to: try teamsFile())
        XCTAssertEqual(
            applied.teams.first { $0.id == role.teamID }?.roles.first { $0.id == role.roleID }?.llmOverride, later)
    }

    /// A Splash override with no `teams.json` on disk to keep 2.0.0's value from: the role has no
    /// override in the shared file — 2.0.0 runs it on its own global slot — and the side file
    /// carries the Splash one.
    func testASplit_withNothingOnDisk_leavesTheRoleInheritingIn200() throws {
        let role = try someRole()
        var file = try teamsFile()
        let t = try XCTUnwrap(file.teams.firstIndex { $0.id == role.teamID })
        let r = try XCTUnwrap(file.teams[t].roles.firstIndex { $0.id == role.roleID })
        file.teams[t].roles[r].llmOverride = splash

        let split = NewerProviderRoleOverrides.split(file) { nil }

        XCTAssertNil(split.teams.teams[t].roles[r].llmOverride)
        XCTAssertEqual(split.side?.overrides, [.init(teamID: role.teamID, roleID: role.roleID, llmOverride: splash)])
    }
}
