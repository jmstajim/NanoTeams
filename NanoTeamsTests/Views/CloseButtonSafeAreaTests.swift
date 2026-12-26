import AppKit
import SwiftUI
import XCTest

@testable import NanoTeams

/// Verifies that `CloseButton`'s background fill stays strictly inside its cell
/// inside a `.titled + .fullSizeContentView` `QuickCapturePanel` instead of
/// bleeding upward into the transparent titlebar safe area (SwiftUI's default
/// `.background(_:ignoresSafeAreaEdges: .all)`).
@MainActor
final class CloseButtonSafeAreaTests: XCTestCase {

    private var panel: QuickCapturePanel!
    private var autosaveName: String?

    override func tearDown() async throws {
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        if let autosaveName {
            NSWindow.removeFrame(usingName: autosaveName)
        }
        autosaveName = nil
        try await super.tearDown()
    }

    /// Collects every descendant `CALayer` whose `backgroundColor` has non-zero alpha.
    private func opaqueBackgroundLayers(in root: CALayer) -> [CALayer] {
        var result: [CALayer] = []
        var stack: [CALayer] = [root]
        while let layer = stack.popLast() {
            if let cgColor = layer.backgroundColor, cgColor.alpha > 0.01 {
                result.append(layer)
            }
            stack.append(contentsOf: layer.sublayers ?? [])
        }
        return result
    }

    private func pressCloseButton(in root: NSView) throws {
        _ = AXUIElementSetAttributeValue(
            AXUIElementCreateApplication(getpid()),
            "AXEnhancedUserInterface" as CFString,
            kCFBooleanTrue
        )
        let childrenSelector = #selector(NSAccessibilityProtocol.accessibilityChildren)
        let labelSelector = #selector(NSAccessibilityProtocol.accessibilityLabel)
        let titleSelector = #selector(NSAccessibilityProtocol.accessibilityTitle)
        let pressSelector = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        var stack: [Any] = [root]
        var visited = 0
        while let item = stack.popLast(), visited < 5_000 {
            visited += 1
            guard let node = item as? NSObject else { continue }
            let label = node.responds(to: labelSelector)
                ? node.perform(labelSelector)?.takeUnretainedValue() as? String
                : nil
            let title = node.responds(to: titleSelector)
                ? node.perform(titleSelector)?.takeUnretainedValue() as? String
                : nil
            if (label == "Close Quick Capture" || title == "Close Quick Capture"),
               node.responds(to: pressSelector) {
                _ = node.perform(pressSelector)
                return
            }
            if node.responds(to: childrenSelector),
               let children = node.perform(childrenSelector)?.takeUnretainedValue() as? [Any] {
                stack.append(contentsOf: children)
            }
        }
        XCTFail("Could not find pressable 'Close Quick Capture' accessibility element")
    }

    private func mountHeaderCloseButton(
        bordered: Bool,
        initialHovered: Bool = false,
        action: @escaping () -> Void = {}
    ) async throws -> NSView {
        if let previousName = autosaveName {
            NSWindow.removeFrame(usingName: previousName)
        }
        let name = "NanoTeams.Test.CloseButton.\(UUID().uuidString)"
        autosaveName = name
        let testPanel = QuickCapturePanel(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 250, height: 255),
            autosaveName: name
        )
        panel = testPanel

        let content = VStack(alignment: .leading, spacing: Spacing.xsPlus) {
            HStack(alignment: .center, spacing: Spacing.small) {
                Text("Tasks")
                    .font(Typography.termXs)
                    .frame(minHeight: 22)
                Spacer(minLength: 0)
                CloseButton(bordered: bordered, _testInitialHovered: initialHovered, action: action)
                    .accessibilityLabel("Close Quick Capture")
            }
            .frame(minHeight: 22)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(Spacing.small)

        testPanel.setContent(content)
        testPanel.orderBack(nil)
        let host = try XCTUnwrap(testPanel.contentView)
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
            if let root = host.layer, !(root.sublayers ?? []).isEmpty {
                break
            }
        }
        return host
    }

    /// Regression test: without `ignoresSafeAreaEdges: []`, `CloseButton`'s
    /// `.background(backgroundFill)` expands upward by 10pt (`y = 0, height = 28`)
    /// into the `.fullSizeContentView` titlebar safe area instead of staying `18×18`
    /// at `y = 10` (`Spacing.small` 8pt padding + 2pt vertical centering in a 22pt row).
    func testBorderedCloseButton_backgroundDoesNotBleedIntoTitlebarSafeArea() async throws {
        let host = try await mountHeaderCloseButton(bordered: true)
        let root = try XCTUnwrap(host.layer)
        let layers = opaqueBackgroundLayers(in: root)
        let cellLayer = try XCTUnwrap(
            layers.first { abs($0.frame.width - 18) < 0.5 },
            "anti-vacuum: expected an 18pt-wide CloseButton background layer; found \(layers.map(\.frame))"
        )

        XCTAssertEqual(cellLayer.frame.height, 18, accuracy: 0.5,
                       "CloseButton background bled vertically into the top safe area: \(cellLayer.frame)")
        XCTAssertGreaterThanOrEqual(cellLayer.frame.minY, Spacing.small,
                                    "CloseButton background must stay below top padding (\(Spacing.small)pt): \(cellLayer.frame)")
    }

    /// Regression test for the exact Quick Capture `×` defect: hovered `bordered: false`
    /// previously expanded 9pt upward (`y = 0, height = 29`) across the top window border
    /// rim instead of staying strictly `20×20` at `y = 9` (`Spacing.small` 8pt + 1pt centering).
    func testBorderlessCloseButton_hoveredBackgroundStaysWithin20x20Cell() async throws {
        let host = try await mountHeaderCloseButton(bordered: false, initialHovered: true)
        let root = try XCTUnwrap(host.layer)
        let layers = opaqueBackgroundLayers(in: root)
        let hoverLayer = try XCTUnwrap(
            layers.first { abs($0.frame.width - 20) < 0.5 },
            "anti-vacuum: expected a 20pt-wide hovered CloseButton layer; found \(layers.map(\.frame))"
        )

        XCTAssertEqual(hoverLayer.frame.height, 20, accuracy: 0.5,
                       "Borderless hovered CloseButton bled vertically into the top safe area: \(hoverLayer.frame)")
        XCTAssertEqual(hoverLayer.frame.minY, Spacing.small + 1, accuracy: 0.5,
                       "Borderless hovered CloseButton must stay centered below top padding: \(hoverLayer.frame)")
    }

    /// Clicking a hovered `CloseButton(bordered: false)` clears `isHovered` immediately
    /// so a reused `QuickCapturePanel` (dismissed via `orderOut(nil)`) cannot keep a stale fill.
    func testBorderlessCloseButton_pressClearsHoveredBackgroundLayer() async throws {
        var didInvokeAction = false
        let host = try await mountHeaderCloseButton(
            bordered: false,
            initialHovered: true,
            action: { didInvokeAction = true }
        )
        let root = try XCTUnwrap(host.layer)
        XCTAssertTrue(
            opaqueBackgroundLayers(in: root).contains { abs($0.frame.width - 20) < 0.5 },
            "anti-vacuum: expected hovered 20pt layer before press"
        )

        try pressCloseButton(in: host)
        var cleared = false
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
            if !opaqueBackgroundLayers(in: root).contains(where: { abs($0.frame.width - 20) < 0.5 }) {
                cleared = true
                break
            }
        }
        XCTAssertTrue(didInvokeAction, "Pressing CloseButton must invoke its action")
        XCTAssertTrue(cleared, "Pressing CloseButton must clear its hovered background fill")
    }

    /// Borderless `CloseButton` (used in `QuickCaptureFormView`) stays transparent
    /// at rest and must never leave an opaque narrow tile bleeding to `y = 0`.
    func testBorderlessCloseButton_atRestHasNoOpaqueTileLayer() async throws {
        let host = try await mountHeaderCloseButton(bordered: false)
        let root = try XCTUnwrap(host.layer)
        let layers = opaqueBackgroundLayers(in: root)
        let narrowTiles = layers.filter { abs($0.frame.width - 20) < 0.5 }
        XCTAssertTrue(
            narrowTiles.isEmpty,
            "borderless CloseButton should stay transparent at rest; found \(narrowTiles.map(\.frame))"
        )
    }

    /// Pins `ignoresSafeAreaEdges: []` on `CloseButton`'s shared background line so
    /// the hovered state of `bordered: false` (which uses the exact same modifier)
    /// stays constrained to its 20×20 cell.
    func testCloseButtonSource_pinsEmptyIgnoredSafeAreaEdges() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("NanoTeams/Views/DesignSystem/CloseButton.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            source.contains(".background(backgroundFill, ignoresSafeAreaEdges: [])"),
            "CloseButton must opt out of safe-area background expansion so hover fill does not clip the panel's top corner"
        )
    }
}
