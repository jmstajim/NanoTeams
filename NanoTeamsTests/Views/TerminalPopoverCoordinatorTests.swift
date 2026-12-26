import AppKit
import SwiftUI
import XCTest
@testable import NanoTeams

/// Off-screen `NSWindow` behavioral tests covering `TerminalPopoverAnchor.Coordinator`
/// lifecycle, layout repositioning, event handling, observer cleanup, and screen placement.
@MainActor
final class TerminalPopoverCoordinatorTests: XCTestCase {

    private var sut: TerminalPopoverAnchor<Text>.Coordinator!
    private var parentWindow: NSWindow!
    private var nonActivatingWindow: NSPanel!
    private var otherWindow: NSWindow!
    private var remoteWindow: NSWindow!
    private var childPanel: TerminalPopoverPanel!
    private var anchorView: NSView!
    private var plainContentView: NSView!
    private var isolatedCenter: NotificationCenter!
    private var presentedFlag = false

    override func setUp() async throws {
        try await super.setUp()
        presentedFlag = false
        let anchor = TerminalPopoverAnchor(
            isPresented: Binding(
                get: { [weak self] in self?.presentedFlag ?? false },
                set: { [weak self] newValue in self?.presentedFlag = newValue }
            ),
            arrowEdge: .bottom,
            colorScheme: .dark,
            contentBuilder: { Text("Popover Content") }
        )
        sut = anchor.makeCoordinator()
        parentWindow = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        parentWindow.isReleasedWhenClosed = false
        nonActivatingWindow = NSPanel(
            contentRect: NSRect(x: 220, y: 220, width: 320, height: 220),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        nonActivatingWindow.isReleasedWhenClosed = false
        otherWindow = NSWindow(
            contentRect: NSRect(x: 900, y: 200, width: 300, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        otherWindow.isReleasedWhenClosed = false
        remoteWindow = NSWindow(
            contentRect: NSRect(x: 900_000, y: 900_000, width: 200, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        remoteWindow.isReleasedWhenClosed = false
        childPanel = TerminalPopoverPanel(
            contentRect: NSRect(x: 240, y: 240, width: 180, height: 120)
        )
        anchorView = NSView(frame: NSRect(x: 40, y: 40, width: 80, height: 24))
        plainContentView = NSView(frame: NSRect(x: 0, y: 0, width: 60, height: 20))
        parentWindow.contentView?.addSubview(anchorView)
        sut.anchorView = anchorView
        isolatedCenter = NotificationCenter()
    }

    override func tearDown() async throws {
        sut?.tearDown()
        parentWindow?.removeChildWindow(childPanel)
        childPanel?.orderOut(nil)
        childPanel?.close()
        parentWindow?.orderOut(nil)
        parentWindow?.close()
        nonActivatingWindow?.orderOut(nil)
        nonActivatingWindow?.close()
        otherWindow?.orderOut(nil)
        otherWindow?.close()
        remoteWindow?.orderOut(nil)
        remoteWindow?.close()
        childPanel = nil
        anchorView = nil
        plainContentView = nil
        parentWindow = nil
        nonActivatingWindow = nil
        otherWindow = nil
        remoteWindow = nil
        isolatedCenter = nil
        sut = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makePresentationBinding(
        onSet: ((Bool) -> Void)? = nil
    ) -> Binding<Bool> {
        Binding(
            get: { [weak self] in self?.presentedFlag ?? false },
            set: { [weak self] newValue in
                self?.presentedFlag = newValue
                onSet?(newValue)
            }
        )
    }

    private func syncCoordinator(
        isPresented: Bool,
        edge: Edge = .bottom,
        scheme: ColorScheme = .dark,
        label: String = "Popover",
        anchor: NSView? = nil,
        onSet: ((Bool) -> Void)? = nil
    ) {
        presentedFlag = isPresented
        sut.sync(
            isPresented: makePresentationBinding(onSet: onSet),
            arrowEdge: edge,
            colorScheme: scheme,
            contentBuilder: { Text(label) },
            anchorView: anchor ?? anchorView
        )
    }

    private func makeKeyEvent(keyCode: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: parentWindow.windowNumber,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    private func makeMouseDownEvent(in window: NSWindow, location: NSPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: location,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        ))
    }

    private func attachPanel(using window: NSWindow? = nil) {
        let host = window ?? parentWindow!
        host.contentView?.addSubview(anchorView)
        syncCoordinator(isPresented: true, anchor: anchorView)
    }

    // MARK: - sync / present / updateOpenPanel / handleWindowChange

    func testSyncWhenPresentedWithWindow_createsPanelAndAttachesChild() async {
        syncCoordinator(isPresented: true)

        let openedPanel = sut.panel
        XCTAssertNotNil(openedPanel)
        XCTAssertTrue(sut.parentWindow === parentWindow)
        XCTAssertTrue(parentWindow.childWindows?.contains(where: { $0 === openedPanel }) == true)
    }

    func testSyncWhenAlreadyOpen_updatesPanelWithoutReplacingInstance() async {
        syncCoordinator(isPresented: true, label: "First")
        let initialPanel = sut.panel

        syncCoordinator(isPresented: true, edge: .top, scheme: .light, label: "Updated")

        XCTAssertTrue(sut.panel === initialPanel)
        XCTAssertNotNil(sut.panel?.contentView)
    }

    func testSyncWhenPresentedFalse_tearsDownOpenPanel() async {
        syncCoordinator(isPresented: true)
        XCTAssertNotNil(sut.panel)

        syncCoordinator(isPresented: false)

        XCTAssertNil(sut.panel)
        XCTAssertNil(sut.parentWindow)
    }

    func testPresentWhenCalledDirectlyWithoutSyncContent_leavesPanelNil() async {
        sut.present(from: anchorView)
        XCTAssertNil(sut.panel)
    }

    func testUpdateOpenPanelWhenClosed_isNoOp() async {
        sut.updateOpenPanel()
        XCTAssertNil(sut.panel)
    }

    func testHandleWindowChange_whenWindowNilOrChanged_tearsDownOrReattaches() async {
        syncCoordinator(isPresented: true)
        let firstPanel = sut.panel
        XCTAssertNotNil(firstPanel)

        sut.handleWindowChange(nil)
        XCTAssertNil(sut.panel)

        sut.handleWindowChange(parentWindow)
        let secondPanel = sut.panel
        XCTAssertNotNil(secondPanel)
        XCTAssertFalse(secondPanel === firstPanel)

        sut.handleWindowChange(nonActivatingWindow)
        let thirdPanel = sut.panel
        XCTAssertNotNil(thirdPanel)
        XCTAssertFalse(thirdPanel === secondPanel)
    }

    // MARK: - handleAnchorLayoutChange / handleContentSizeChange / reposition

    func testHandleAnchorLayoutChange_whenAnchorMoves_repositionsPanel() async {
        syncCoordinator(isPresented: true)
        let initialFrame = sut.panel?.frame

        anchorView.frame = NSRect(x: 260, y: 180, width: 80, height: 24)
        sut.handleAnchorLayoutChange()

        XCTAssertNotEqual(sut.panel?.frame, initialFrame)
    }

    func testHandleAnchorLayoutChange_whenAnchorUnchanged_keepsPanelFrame() async {
        syncCoordinator(isPresented: true)
        let initialFrame = sut.panel?.frame

        sut.handleAnchorLayoutChange()

        XCTAssertEqual(sut.panel?.frame, initialFrame)
    }

    func testHandleContentSizeChange_ignoresInvalidOrTinyDeltaAndUpdatesMeasuredSize() async {
        syncCoordinator(isPresented: true)
        sut.panel?.contentView = plainContentView
        let initialFrame = sut.panel?.frame
        let initialSize = sut.lastMeasuredSize

        sut.handleContentSizeChange(CGSize(width: -1, height: 100))
        sut.handleContentSizeChange(CGSize(width: CGFloat.nan, height: 100))
        sut.handleContentSizeChange(CGSize(width: 0, height: 100))
        XCTAssertEqual(sut.lastMeasuredSize, initialSize)
        XCTAssertEqual(sut.panel?.frame, initialFrame)

        sut.handleContentSizeChange(CGSize(width: initialSize.width + 0.2, height: initialSize.height))
        XCTAssertEqual(sut.lastMeasuredSize, initialSize)
        XCTAssertEqual(sut.panel?.frame, initialFrame)

        sut.handleContentSizeChange(CGSize(width: 340, height: 210))
        XCTAssertEqual(sut.lastMeasuredSize, CGSize(width: 340, height: 210))
        XCTAssertEqual(sut.panel?.frame.size, CGSize(width: 340, height: 210))
    }

    func testRepositionWhenClosed_isNoOp() async {
        sut.reposition()
        XCTAssertNil(sut.panel)
    }

    // MARK: - handleLocalEvent

    func testHandleLocalEvent_nonEscapeKey_passesEventThroughWithoutDismissing() async throws {
        syncCoordinator(isPresented: true)
        let activePanel = try XCTUnwrap(sut.panel)
        let returnEvent = try makeKeyEvent(keyCode: 36)

        let returned = sut.handleLocalEvent(returnEvent, activePanel: activePanel)

        XCTAssertTrue(returned === returnEvent)
        XCTAssertNotNil(sut.panel)
    }

    func testHandleLocalEvent_escapeWithoutChild_dismissesAndConsumesEvent() async throws {
        syncCoordinator(isPresented: true)
        let activePanel = try XCTUnwrap(sut.panel)
        let escapeEvent = try makeKeyEvent(keyCode: 53)

        let returned = sut.handleLocalEvent(escapeEvent, activePanel: activePanel)

        XCTAssertNil(returned)
        XCTAssertNil(sut.panel)
        XCTAssertFalse(presentedFlag)
    }

    func testHandleLocalEvent_escapeWithChildPopover_keepsParentOpen() async throws {
        syncCoordinator(isPresented: true)
        let activePanel = try XCTUnwrap(sut.panel)
        activePanel.addChildWindow(childPanel, ordered: .above)
        let escapeEvent = try makeKeyEvent(keyCode: 53)

        let returned = sut.handleLocalEvent(escapeEvent, activePanel: activePanel)

        XCTAssertTrue(returned === escapeEvent)
        XCTAssertNotNil(sut.panel)
    }

    func testHandleLocalEvent_clickInsidePanelSubtree_keepsPanelOpen() async throws {
        syncCoordinator(isPresented: true)
        let activePanel = try XCTUnwrap(sut.panel)
        activePanel.addChildWindow(childPanel, ordered: .above)
        let insideChildClick = try makeMouseDownEvent(in: childPanel, location: NSPoint(x: 10, y: 10))

        let returned = sut.handleLocalEvent(insideChildClick, activePanel: activePanel)

        XCTAssertTrue(returned === insideChildClick)
        XCTAssertNotNil(sut.panel)
    }

    func testHandleLocalEvent_clickOnAnchor_dismissesAndSwallowsEvent() async throws {
        syncCoordinator(isPresented: true)
        let activePanel = try XCTUnwrap(sut.panel)
        let anchorClick = try makeMouseDownEvent(
            in: parentWindow,
            location: NSPoint(x: anchorView.frame.midX, y: anchorView.frame.midY)
        )

        let returned = sut.handleLocalEvent(anchorClick, activePanel: activePanel)

        XCTAssertNil(returned)
        XCTAssertNil(sut.panel)
    }

    func testHandleLocalEvent_clickOutsideAnchor_dismissesAndPassesEventThrough() async throws {
        syncCoordinator(isPresented: true)
        let activePanel = try XCTUnwrap(sut.panel)
        let outsideClick = try makeMouseDownEvent(in: otherWindow, location: NSPoint(x: 20, y: 20))

        let returned = sut.handleLocalEvent(outsideClick, activePanel: activePanel)

        XCTAssertTrue(returned === outsideClick)
        XCTAssertNil(sut.panel)
    }

    // MARK: - Observers & Dismissal

    func testWindowObservers_moveResizeAndMiniaturize_repositionAndDismiss() async throws {
        attachPanel(using: nonActivatingWindow)
        let initialFrame = sut.panel?.frame

        anchorView.frame = NSRect(x: 180, y: 120, width: 80, height: 24)
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: nonActivatingWindow)
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: nonActivatingWindow)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertNotEqual(sut.panel?.frame, initialFrame)

        NotificationCenter.default.post(name: NSWindow.willMiniaturizeNotification, object: nonActivatingWindow)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertNil(sut.panel)
    }

    func testWindowObservers_willClose_dismissesOpenPanel() async throws {
        syncCoordinator(isPresented: true)
        XCTAssertNotNil(sut.panel)

        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: parentWindow)
        try await Task.sleep(for: .milliseconds(40))

        XCTAssertNil(sut.panel)
    }

    func testActivationDismissObservers_onIsolatedCenter_dismissesOnResignMainAndResignActive() async throws {
        syncCoordinator(isPresented: true)
        sut.installActivationDismissObservers(parentWindow: parentWindow, center: isolatedCenter)

        isolatedCenter.post(name: NSWindow.didResignMainNotification, object: parentWindow)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertNil(sut.panel)

        syncCoordinator(isPresented: true)
        sut.installActivationDismissObservers(parentWindow: parentWindow, center: isolatedCenter)

        isolatedCenter.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertNil(sut.panel)
    }

    func testDismissFromAppKit_guardsReentryAndClosesNestedChildPopover() async throws {
        var childDismissCount = 0
        syncCoordinator(isPresented: true, onSet: { [weak self] newValue in
            guard !newValue else { return }
            self?.sut.dismissFromAppKit()
        })
        let activePanel = try XCTUnwrap(sut.panel)
        childPanel.onDismissRequested = { childDismissCount += 1 }
        activePanel.addChildWindow(childPanel, ordered: .above)

        sut.dismissFromAppKit()

        XCTAssertNil(sut.panel)
        XCTAssertFalse(presentedFlag)
        XCTAssertEqual(childDismissCount, 1)
    }

    func testInstallEventMonitors_installsAndTearDownRemovesCleanly() async {
        sut.installEventMonitors(clickMask: [.leftMouseDown])
        sut.tearDown()
        sut.tearDown()
        XCTAssertNil(sut.panel)
    }

    func testHandleGlobalClick_ignoresClosedOrInsidePointAndDismissesOutside() async throws {
        sut.handleGlobalClick(at: CGPoint(x: 10, y: 10))
        XCTAssertNil(sut.panel)

        syncCoordinator(isPresented: true)
        let activePanel = try XCTUnwrap(sut.panel)
        activePanel.orderFront(nil)
        let insidePoint = CGPoint(x: activePanel.frame.midX, y: activePanel.frame.midY)
        sut.handleGlobalClick(at: insidePoint)
        XCTAssertNotNil(sut.panel)

        let outsidePoint = CGPoint(x: activePanel.frame.maxX + 500, y: activePanel.frame.maxY + 500)
        sut.handleGlobalClick(at: outsidePoint)
        XCTAssertNil(sut.panel)
    }

    // MARK: - visibleFrame

    func testVisibleFrame_resolvesMatchingScreenAndFallbackForRemoteAnchor() async {
        let onScreen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let matchingRect = CGRect(x: onScreen.midX, y: onScreen.midY, width: 40, height: 24)
        let matchedFrame = sut.visibleFrame(for: matchingRect, parentWindow: otherWindow)
        XCTAssertGreaterThan(matchedFrame.width, 0)
        XCTAssertGreaterThan(matchedFrame.height, 0)

        let farRect = CGRect(x: 900_000, y: 900_000, width: 40, height: 24)
        let fallbackFrame = sut.visibleFrame(for: farRect, parentWindow: remoteWindow)

        XCTAssertGreaterThan(fallbackFrame.width, 0)
        XCTAssertGreaterThan(fallbackFrame.height, 0)
    }
}
