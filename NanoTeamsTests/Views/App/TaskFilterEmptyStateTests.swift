import XCTest

@testable import NanoTeams

@MainActor
final class TaskFilterEmptyStateTests: XCTestCase {

    func testSearchTextOverridesEveryFilter() {
        for filter in TaskFilter.allCases {
            let state = TaskFilterEmptyState.for(filter, searchText: "deploy")
            XCTAssertEqual(state.icon, "magnifyingglass", "\(filter)")
            XCTAssertEqual(state.title, "No Results", "\(filter)")
            XCTAssertEqual(state.subtitle, "Try a different search", "\(filter)")
        }
    }

    func testEmptySearchTextMapsEveryFilterToDedicatedCopy() {
        let done = TaskFilterEmptyState.for(.done, searchText: "")
        XCTAssertEqual(done.icon, "checkmark.circle")
        XCTAssertEqual(done.title, "No Completed Tasks")

        let running = TaskFilterEmptyState.for(.running, searchText: "")
        XCTAssertEqual(running.icon, "circle.inset.filled")
        XCTAssertEqual(running.title, "No Active Tasks")

        let all = TaskFilterEmptyState.for(.all, searchText: "")
        XCTAssertEqual(all.icon, "tray")
        XCTAssertEqual(all.title, "No Tasks")

        let recurring = TaskFilterEmptyState.for(.recurring, searchText: "")
        XCTAssertEqual(recurring.icon, "repeat")
        XCTAssertEqual(recurring.title, "No Recurring Tasks")
    }
}
