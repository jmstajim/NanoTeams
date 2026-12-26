import Foundation
import XCTest
@testable import NanoTeams

/// Tests for `ImportExportPanelHelper.writeExportData(_:to:)` covering success and file-access failure paths.
final class ImportExportPanelHelperTests: XCTestCase {

    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nanoteams-export-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
        super.tearDown()
    }

    func testWriteExportData_toWritableFileURL_writesExactBytes() throws {
        let targetURL = tempDirectory.appendingPathComponent("team.json")
        let expected = Data(#"{"name":"Test Team"}"#.utf8)

        try ImportExportPanelHelper.writeExportData(expected, to: targetURL)

        let written = try Data(contentsOf: targetURL)
        XCTAssertEqual(written, expected)
    }

    func testWriteExportData_toMissingParentDirectory_throwsFileAccessError() {
        let missingURL = tempDirectory
            .appendingPathComponent("missing-subdir", isDirectory: true)
            .appendingPathComponent("team.json")
        let payload = Data("{}".utf8)

        XCTAssertThrowsError(try ImportExportPanelHelper.writeExportData(payload, to: missingURL)) { error in
            XCTAssertTrue(Self.isFileAccessError(error))
        }
    }

    private static func isFileAccessError(_ error: Error) -> Bool {
        if case ImportExportError.fileAccessError = error { return true }
        return false
    }
}
