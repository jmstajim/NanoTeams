import XCTest

@testable import NanoTeams

/// Pins `BashRestrictionLevel`'s case list/order (declaration order = the
/// Settings picker order), the metadata-completeness contract, and the removal
/// of legacy `.off` (no backward compatibility).
final class BashRestrictionLevelTests: XCTestCase {

    func testAllCases_orderPinsThePicker() {
        // Ascending strictness (loosest -> strictest): [Permissive | Standard | Strict].
        XCTAssertEqual(BashRestrictionLevel.allCases, [.permissive, .standard, .strict])
    }

    func testMetadata_nonEmpty() {
        for level in BashRestrictionLevel.allCases {
            XCTAssertFalse(level.displayName.isEmpty, "\(level) displayName must be non-empty")
            XCTAssertFalse(level.settingDescription.isEmpty, "\(level) settingDescription must be non-empty")
            XCTAssertFalse(level.judgeGuidance.isEmpty, "\(level) judgeGuidance must be non-empty")
        }
    }

    func testOff_rawValue_isRejected() {
        // Judge enablement is controlled by `BashPolicy.judgeEnabled`, not `restrictionLevel`.
        XCTAssertNil(BashRestrictionLevel(rawValue: "off"))
    }
}
