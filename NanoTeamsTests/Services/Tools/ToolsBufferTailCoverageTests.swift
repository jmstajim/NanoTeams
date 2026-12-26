import Foundation
import XCTest

@testable import NanoTeams

/// RED: skip line/column boundary parsing in `XcodeBuildHelpers` or domain/tool tail helpers → the parsed-field assertion fails.
final class ToolsBufferTailCoverageTests: XCTestCase {

    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ToolsBufferTailCoverageTests-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        temporaryDirectory = nil
        try super.tearDownWithError()
    }

    // MARK: - GeneratedTeamHandlers (decodingMessage coding path)

    func testCreateTeamTool_invalidNestedRoleField_reportsArrayIndexAndFieldPath() async throws {
        let tool = CreateTeamTool()
        let context = ToolExecutionContext(
            workFolderRoot: temporaryDirectory,
            taskID: 1,
            runID: 1,
            roleID: "supervisor",
            stepID: "supervisor"
        )
        let invalidConfig: [String: Any] = [
            "name": "Sample Team",
            "description": "Tests nested coding path reporting",
            "supervisor_mode": "manual",
            "acceptance_mode": "final_only",
            "roles": [
                [
                    "name": 123,
                    "prompt": "Handle tasks.",
                    "produces_artifacts": ["Plan"],
                    "requires_artifacts": ["Supervisor Task"],
                ]
            ],
            "artifacts": [
                ["name": "Plan", "description": "Execution plan."]
            ],
            "supervisor_requires": ["Plan"],
        ]

        let result = await tool.handle(context: context, args: ["team_config": invalidConfig])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(
            result.outputJSON.contains("roles[0].name"),
            "Expected nested coding path roles[0].name in error envelope; got: \(result.outputJSON)"
        )
    }

    // MARK: - SandboxPathResolver (resolveExistingUnicodeForm)

    func testResolveExistingUnicodeForm_returnsNilWhenMissingAndResolvesExistingCanonicalForm() throws {
        let composedName = "café.txt"
        let decomposedName = composedName.decomposedStringWithCanonicalMapping
        let fileURL = temporaryDirectory.appendingPathComponent(composedName)
        try Data("hello".utf8).write(to: fileURL)

        let missing = SandboxPathResolver.resolveExistingUnicodeForm(
            under: temporaryDirectory,
            components: ["absent-\(composedName)"]
        )
        XCTAssertNil(missing)

        let resolvedFromDecomposed = SandboxPathResolver.resolveExistingUnicodeForm(
            under: temporaryDirectory,
            components: [decomposedName]
        )
        XCTAssertEqual(resolvedFromDecomposed?.lastPathComponent, composedName)
    }

    // MARK: - XcodeBuildHelpers missing directory

    func testFetchAvailableSchemes_whenWorkFolderDoesNotExist_returnsEmptyList() async {
        let missingDirectory = temporaryDirectory.appendingPathComponent("does-not-exist", isDirectory: true)
        let schemes = await XcodeBuildHelpers.fetchAvailableSchemes(
            workFolderRoot: missingDirectory,
            runner: RecordingXcodebuildRunner()
        )
        XCTAssertTrue(schemes.isEmpty)
    }
}
