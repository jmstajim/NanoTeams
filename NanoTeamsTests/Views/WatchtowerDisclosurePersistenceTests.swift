import AppKit
import SwiftUI
import XCTest

@testable import NanoTeams

/// End-to-end rendered tests verifying that Watchtower's collapsible section toggles
/// (`WatchtowerAutovisorCard`, `WatchtowerSetupSection`, `WatchtowerTimeline`) persist
/// in `UserDefaults` via `@AppStorage`, restore across view remounts, and preserve the
/// Autovisor disclosure preference when Autovisor is temporarily disabled or switched
/// across folders.
@MainActor
final class WatchtowerDisclosurePersistenceTests: NTMSOrchestratorTestBase, @unchecked Sendable {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var configuration: StoreConfiguration!
    private var monitor: LLMStatusMonitor!
    private var dictation: DictationService!
    private var window: NSWindow!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "com.nanoteams.tests.watchtower-disclosure.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        configuration = StoreConfiguration(storage: InMemoryConfigurationStorage())
        monitor = LLMStatusMonitor()
        dictation = DictationService()
    }

    override func tearDown() async throws {
        window?.orderOut(nil)
        window?.close()
        window = nil
        dictation = nil
        monitor = nil
        configuration = nil
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    // MARK: - Accessibility helpers

    private func wakeAccessibility() {
        _ = AXUIElementSetAttributeValue(
            AXUIElementCreateApplication(getpid()),
            "AXEnhancedUserInterface" as CFString,
            kCFBooleanTrue
        )
    }

    private func ask(_ object: NSObject, _ selector: Selector) -> Any? {
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector)?.takeUnretainedValue()
    }

    private func accessibilityNodes(of root: NSView) -> [NSObject] {
        var nodes: [NSObject] = []
        var stack: [Any] = [root]
        var visited = 0
        while let item = stack.popLast(), visited < 20_000 {
            visited += 1
            guard let object = item as? NSObject else { continue }
            nodes.append(object)
            stack.append(contentsOf: ask(object, #selector(NSAccessibilityProtocol.accessibilityChildren)) as? [Any] ?? [])
        }
        return nodes
    }

    private func textOf(_ node: NSObject) -> [String] {
        var out: [String] = []
        for selector in [
            #selector(NSAccessibilityProtocol.accessibilityTitle),
            #selector(NSAccessibilityProtocol.accessibilityLabel),
            #selector(NSAccessibilityProtocol.accessibilityValue)
        ] {
            switch ask(node, selector) {
            case let text as String where !text.isEmpty:
                out.append(text)
            case let text as NSAttributedString where text.length > 0:
                out.append(text.string)
            default:
                break
            }
        }
        return out
    }

    private func accessibleTexts(of root: NSView) -> [String] {
        accessibilityNodes(of: root).flatMap(textOf)
    }

    private func mount<V: View>(_ view: V, waitingFor sentinel: String) async throws -> (NSView, [String]) {
        window?.orderOut(nil)
        window?.close()

        let wrapped = view
            .defaultAppStorage(try XCTUnwrap(defaults))
            .environment(try XCTUnwrap(sut))
            .environment(try XCTUnwrap(sut).engineState)
            .environment(try XCTUnwrap(configuration))
            .environment(try XCTUnwrap(monitor))
            .environment(try XCTUnwrap(dictation))
            .frame(width: 640, height: 700)

        let host = NSHostingView(rootView: wrapped)
        let nextWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 640, height: 700),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        nextWindow.isReleasedWhenClosed = false
        nextWindow.contentView = host
        nextWindow.orderBack(nil)
        window = nextWindow

        wakeAccessibility()
        var texts: [String] = []
        for _ in 0..<25 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            texts = accessibleTexts(of: host)
            if texts.contains(where: { $0.contains(sentinel) }) {
                break
            }
        }
        return (host, texts)
    }

    private func pressButton(titled title: String, in host: NSView) throws {
        let pressSelector = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        let button = try XCTUnwrap(
            accessibilityNodes(of: host).first { node in
                textOf(node).contains(title) && node.responds(to: pressSelector)
            },
            "Could not find pressable accessibility element '\(title)'; texts=\(accessibleTexts(of: host).prefix(30))"
        )
        _ = button.perform(pressSelector)
    }

    private func waitForText(_ needle: String, in host: NSView) async throws -> [String] {
        var texts: [String] = []
        for _ in 0..<25 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            texts = accessibleTexts(of: host)
            if texts.contains(where: { $0.contains(needle) }) {
                return texts
            }
        }
        return texts
    }

    private func configureRealWorkFolderWithAutovisor(enabled: Bool) async throws {
        let store = try XCTUnwrap(sut)
        let folderURL = tempDir.appendingPathComponent("WatchtowerFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        await store.openWorkFolder(folderURL)
        await store.mutateWorkFolder { projection in
            projection.settings.autovisorGoal = "Help organize daily plans and delegated tasks."
            projection.settings.autovisorMemory = "Remembered scratchpad note."
            projection.settings.autovisorEnabled = enabled
        }
    }

    // MARK: - Key conventions

    func testUserDefaultsKeys_followUINamingConventionAndAreDistinct() {
        let keys = [
            UserDefaultsKeys.watchtowerAutovisorExpanded,
            UserDefaultsKeys.watchtowerSetupExpanded,
            UserDefaultsKeys.watchtowerTimelineExpanded
        ]
        XCTAssertEqual(Set(keys).count, 3)
        for key in keys {
            XCTAssertTrue(key.hasPrefix("NanoTeams.ui."), key)
            XCTAssertTrue(key.hasSuffix(".v1"), key)
        }
    }

    // MARK: - WatchtowerAutovisorCard

    func testAutovisorCard_defaultsCollapsed_persistsExpandAndSurvivesRemount() async throws {
        try await configureRealWorkFolderWithAutovisor(enabled: true)

        let (host, initialTexts) = try await mount(WatchtowerAutovisorCard(), waitingFor: "Goal & memory ▾")
        XCTAssertTrue(initialTexts.contains("Goal & memory ▾"), "\(initialTexts)")
        XCTAssertFalse(initialTexts.contains("Hide ▴"), "\(initialTexts)")

        try pressButton(titled: "Goal & memory ▾", in: host)
        let expandedTexts = try await waitForText("Hide ▴", in: host)
        XCTAssertTrue(expandedTexts.contains("Hide ▴"), "\(expandedTexts)")
        XCTAssertEqual(defaults.object(forKey: UserDefaultsKeys.watchtowerAutovisorExpanded) as? Bool, true)

        // Remount a fresh view instance reading the same defaults suite.
        let (_, remountedTexts) = try await mount(WatchtowerAutovisorCard(), waitingFor: "Hide ▴")
        XCTAssertTrue(remountedTexts.contains("Hide ▴"), "\(remountedTexts)")
        XCTAssertFalse(remountedTexts.contains("Goal & memory ▾"), "\(remountedTexts)")
    }

    func testAutovisorCard_disablingAutovisorHidesDrawerWithoutWipingSavedPreference() async throws {
        try await configureRealWorkFolderWithAutovisor(enabled: true)
        defaults.set(true, forKey: UserDefaultsKeys.watchtowerAutovisorExpanded)

        let (host, initialTexts) = try await mount(WatchtowerAutovisorCard(), waitingFor: "Hide ▴")
        XCTAssertTrue(initialTexts.contains("Hide ▴"), "\(initialTexts)")

        let store = try XCTUnwrap(sut)
        await store.mutateWorkFolder { $0.settings.autovisorEnabled = false }
        let disabledTexts = try await waitForText("Off", in: host)
        XCTAssertFalse(disabledTexts.contains("Hide ▴"), "\(disabledTexts)")
        XCTAssertEqual(
            defaults.object(forKey: UserDefaultsKeys.watchtowerAutovisorExpanded) as? Bool,
            true,
            "Turning Autovisor off (or switching to a folder with Autovisor off) must not erase the saved expanded preference"
        )

        await store.mutateWorkFolder { $0.settings.autovisorEnabled = true }
        let reenabledTexts = try await waitForText("Hide ▴", in: host)
        XCTAssertTrue(reenabledTexts.contains("Hide ▴"), "\(reenabledTexts)")
    }

    func testAutovisorCard_mountingAlreadyExpanded_seedsEditorsAndPersistsCollapse() async throws {
        try await configureRealWorkFolderWithAutovisor(enabled: true)
        defaults.set(true, forKey: UserDefaultsKeys.watchtowerAutovisorExpanded)

        let (host, initialTexts) = try await mount(WatchtowerAutovisorCard(), waitingFor: "Hide ▴")
        XCTAssertTrue(initialTexts.contains("Hide ▴"), "\(initialTexts)")
        let memoryTexts = try await waitForText("Remembered scratchpad note.", in: host)
        XCTAssertTrue(
            memoryTexts.contains(where: { $0.contains("Remembered scratchpad note.") }),
            "Expected seeded memory text on expanded mount; got \(memoryTexts)"
        )
        XCTAssertTrue(
            memoryTexts.contains(where: { $0.contains("Help organize daily plans and delegated tasks.") }),
            "Expected seeded goal text on expanded mount; got \(memoryTexts)"
        )

        try pressButton(titled: "Hide ▴", in: host)
        let collapsedTexts = try await waitForText("Goal & memory ▾", in: host)
        XCTAssertTrue(collapsedTexts.contains("Goal & memory ▾"), "\(collapsedTexts)")
        XCTAssertEqual(defaults.object(forKey: UserDefaultsKeys.watchtowerAutovisorExpanded) as? Bool, false)
    }

    func testAutovisorCard_externalAgentDriver_persistsExpandAndCollapse() async throws {
        try await configureRealWorkFolderWithAutovisor(enabled: true)
        let store = try XCTUnwrap(sut)
        await store.mutateWorkFolder { $0.settings.autovisorDriver = .externalAgent }

        let (host, initialTexts) = try await mount(WatchtowerAutovisorCard(), waitingFor: "Goal ▾")
        XCTAssertTrue(initialTexts.contains("Goal ▾"), "\(initialTexts)")

        try pressButton(titled: "Goal ▾", in: host)
        let expandedTexts = try await waitForText("Hide ▴", in: host)
        XCTAssertTrue(expandedTexts.contains("Hide ▴"), "\(expandedTexts)")
        XCTAssertEqual(defaults.object(forKey: UserDefaultsKeys.watchtowerAutovisorExpanded) as? Bool, true)

        let (remountHost, remountTexts) = try await mount(WatchtowerAutovisorCard(), waitingFor: "Hide ▴")
        XCTAssertTrue(remountTexts.contains("Hide ▴"), "\(remountTexts)")

        try pressButton(titled: "Hide ▴", in: remountHost)
        let collapsedTexts = try await waitForText("Goal ▾", in: remountHost)
        XCTAssertTrue(collapsedTexts.contains("Goal ▾"), "\(collapsedTexts)")
        XCTAssertEqual(defaults.object(forKey: UserDefaultsKeys.watchtowerAutovisorExpanded) as? Bool, false)
    }

    func testAutovisorCard_mountingAlreadyExpanded_doesNotOverwriteNewerGoalOrMemoryAfterUnmount() async throws {
        try await configureRealWorkFolderWithAutovisor(enabled: true)
        defaults.set(true, forKey: UserDefaultsKeys.watchtowerAutovisorExpanded)

        let (host, _) = try await mount(WatchtowerAutovisorCard(), waitingFor: "Hide ▴")
        _ = try await waitForText("Remembered scratchpad note.", in: host)

        // Simulate navigating away from Watchtower within the 500ms autosave window
        // without typing anything into Goal or Memory.
        window?.orderOut(nil)
        window?.close()
        window = nil

        let store = try XCTUnwrap(sut)
        await store.updateAutovisorGoal("Newer goal from Settings")
        await store.updateAutovisorMemory("Newer memory from update_scratchpad")

        try await Task.sleep(for: .milliseconds(700))

        XCTAssertEqual(
            store.workFolder?.settings.autovisorGoal,
            "Newer goal from Settings",
            "seed() on expanded mount must not schedule a stale goal save that overwrites newer edits"
        )
        XCTAssertEqual(
            store.workFolder?.settings.autovisorMemory,
            "Newer memory from update_scratchpad",
            "seed() on expanded mount must not schedule a stale memory save that overwrites scratchpad updates"
        )
    }

    func testAutovisorCard_mountingAlreadyExpanded_doesNotClobberAnotherWorkFolderAfterSwitch() async throws {
        let store = try XCTUnwrap(sut)
        let folderA = tempDir.appendingPathComponent("FolderA", isDirectory: true)
        let folderB = tempDir.appendingPathComponent("FolderB", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)

        await store.openWorkFolder(folderB)
        await store.mutateWorkFolder {
            $0.settings.autovisorGoal = "Goal B"
            $0.settings.autovisorMemory = "Memory B"
            $0.settings.autovisorEnabled = true
        }

        await store.openWorkFolder(folderA)
        await store.mutateWorkFolder {
            $0.settings.autovisorGoal = "Goal A"
            $0.settings.autovisorMemory = "Memory A"
            $0.settings.autovisorEnabled = true
        }

        defaults.set(true, forKey: UserDefaultsKeys.watchtowerAutovisorExpanded)
        let (host, _) = try await mount(WatchtowerAutovisorCard(), waitingFor: "Hide ▴")
        _ = try await waitForText("Memory A", in: host)

        window?.orderOut(nil)
        window?.close()
        window = nil

        await store.openWorkFolder(folderB)
        try await Task.sleep(for: .milliseconds(700))

        XCTAssertEqual(store.workFolder?.settings.autovisorGoal, "Goal B")
        XCTAssertEqual(store.workFolder?.settings.autovisorMemory, "Memory B")
    }

    func testAutovisorCard_switchingWorkFoldersWhileExpanded_reseedsGoalMemoryAndClips() async throws {
        let store = try XCTUnwrap(sut)
        let folderA = tempDir.appendingPathComponent("LiveFolderA", isDirectory: true)
        let folderB = tempDir.appendingPathComponent("LiveFolderB", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)

        await store.openWorkFolder(folderB)
        await store.mutateWorkFolder {
            $0.settings.autovisorGoal = "Goal Beta"
            $0.settings.autovisorMemory = "Memory Beta"
            $0.settings.autovisorGoalClips = ["Clip Beta"]
            $0.settings.autovisorEnabled = true
        }

        await store.openWorkFolder(folderA)
        await store.mutateWorkFolder {
            $0.settings.autovisorGoal = "Goal Alpha"
            $0.settings.autovisorMemory = "Memory Alpha"
            $0.settings.autovisorGoalClips = ["Clip Alpha"]
            $0.settings.autovisorEnabled = true
        }

        defaults.set(true, forKey: UserDefaultsKeys.watchtowerAutovisorExpanded)
        let (host, _) = try await mount(WatchtowerAutovisorCard(), waitingFor: "Hide ▴")
        let textsA = try await waitForText("Memory Alpha", in: host)
        XCTAssertTrue(textsA.contains(where: { $0.contains("Goal Alpha") }), "\(textsA)")
        XCTAssertTrue(textsA.contains(where: { $0.contains("Clip Alpha") }), "\(textsA)")

        // Switch folders while WatchtowerAutovisorCard remains mounted & expanded.
        await store.openWorkFolder(folderB)
        let textsB = try await waitForText("Memory Beta", in: host)
        XCTAssertTrue(textsB.contains(where: { $0.contains("Goal Beta") }), "\(textsB)")
        XCTAssertTrue(textsB.contains(where: { $0.contains("Clip Beta") }), "\(textsB)")
        XCTAssertFalse(textsB.contains(where: { $0.contains("Clip Alpha") }), "\(textsB)")

        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(store.workFolder?.settings.autovisorGoal, "Goal Beta")
        XCTAssertEqual(store.workFolder?.settings.autovisorMemory, "Memory Beta")
        XCTAssertEqual(store.workFolder?.settings.autovisorGoalClips, ["Clip Beta"])
    }

    private func allTextViews(in root: NSView) -> [NSTextView] {
        var result: [NSTextView] = []
        var stack: [NSView] = [root]
        while let view = stack.popLast() {
            if let tv = view as? NSTextView {
                result.append(tv)
            }
            stack.append(contentsOf: view.subviews)
        }
        return result
    }

    func testAutovisorCard_mountingAlreadyExpanded_realUserEditStillPersists() async throws {
        try await configureRealWorkFolderWithAutovisor(enabled: true)
        defaults.set(true, forKey: UserDefaultsKeys.watchtowerAutovisorExpanded)

        let (host, _) = try await mount(WatchtowerAutovisorCard(), waitingFor: "Hide ▴")
        _ = try await waitForText("Remembered scratchpad note.", in: host)

        let memoryTextView = try XCTUnwrap(
            allTextViews(in: host).first { $0.string == "Remembered scratchpad note." },
            "anti-vacuum: expected seeded memory NSTextView; found \(allTextViews(in: host).map(\.string))"
        )
        memoryTextView.string = "Updated memory typed by user"
        memoryTextView.didChangeText()

        let store = try XCTUnwrap(sut)
        var persisted = false
        for _ in 0..<25 {
            try await Task.sleep(for: .milliseconds(50))
            if store.workFolder?.settings.autovisorMemory == "Updated memory typed by user" {
                persisted = true
                break
            }
        }
        XCTAssertTrue(
            persisted,
            "Genuine edit after expanded seed() must still autosave; got \(String(describing: store.workFolder?.settings.autovisorMemory))"
        )
    }

    // MARK: - WatchtowerSetupSection

    func testSetupSection_defaultsCollapsed_persistsExpandAndSurvivesRemount() async throws {
        let (host, initialTexts) = try await mount(WatchtowerSetupSection(), waitingFor: "Show ▾")
        XCTAssertTrue(initialTexts.contains("Show ▾"), "\(initialTexts)")
        XCTAssertFalse(initialTexts.contains("Hide ▴"), "\(initialTexts)")

        try pressButton(titled: "Show ▾", in: host)
        let expandedTexts = try await waitForText("Hide ▴", in: host)
        XCTAssertTrue(expandedTexts.contains("Hide ▴"), "\(expandedTexts)")
        XCTAssertEqual(defaults.object(forKey: UserDefaultsKeys.watchtowerSetupExpanded) as? Bool, true)

        let (remountHost, remountedTexts) = try await mount(WatchtowerSetupSection(), waitingFor: "Hide ▴")
        XCTAssertTrue(remountedTexts.contains("Hide ▴"), "\(remountedTexts)")
        XCTAssertFalse(remountedTexts.contains("Show ▾"), "\(remountedTexts)")

        try pressButton(titled: "Hide ▴", in: remountHost)
        let collapsedTexts = try await waitForText("Show ▾", in: remountHost)
        XCTAssertTrue(collapsedTexts.contains("Show ▾"), "\(collapsedTexts)")
        XCTAssertEqual(defaults.object(forKey: UserDefaultsKeys.watchtowerSetupExpanded) as? Bool, false)
    }

    // MARK: - WatchtowerTimeline

    func testTimeline_defaultsExpanded_persistsCollapseAndSurvivesRemount() async throws {
        let timeline = WatchtowerTimeline(
            onTaskSelect: { _ in },
            fillsAvailableHeight: true,
            clearedUpToDate: .constant(nil)
        )
        let (host, initialTexts) = try await mount(timeline, waitingFor: "Hide recent activity")
        XCTAssertTrue(initialTexts.contains("Hide recent activity"), "\(initialTexts)")
        XCTAssertFalse(initialTexts.contains("Show recent activity"), "\(initialTexts)")

        try pressButton(titled: "Hide recent activity", in: host)
        let collapsedTexts = try await waitForText("Show recent activity", in: host)
        XCTAssertTrue(collapsedTexts.contains("Show recent activity"), "\(collapsedTexts)")
        XCTAssertEqual(defaults.object(forKey: UserDefaultsKeys.watchtowerTimelineExpanded) as? Bool, false)

        let remounted = WatchtowerTimeline(
            onTaskSelect: { _ in },
            fillsAvailableHeight: true,
            clearedUpToDate: .constant(nil)
        )
        let (remountHost, remountedTexts) = try await mount(remounted, waitingFor: "Show recent activity")
        XCTAssertTrue(remountedTexts.contains("Show recent activity"), "\(remountedTexts)")
        XCTAssertFalse(remountedTexts.contains("Hide recent activity"), "\(remountedTexts)")

        try pressButton(titled: "Show recent activity", in: remountHost)
        let reexpandedTexts = try await waitForText("Hide recent activity", in: remountHost)
        XCTAssertTrue(reexpandedTexts.contains("Hide recent activity"), "\(reexpandedTexts)")
        XCTAssertEqual(defaults.object(forKey: UserDefaultsKeys.watchtowerTimelineExpanded) as? Bool, true)
    }
}
