import AppKit
import QuickLookUI
import SwiftUI

// MARK: - Terminal Popover Layout

/// Pure screen-space placement math for square `TerminalPopover` panels.
///
/// Coordinates use AppKit's bottom-left screen coordinate system (`+y` points upward).
/// `preferredEdge` mirrors macOS SwiftUI's `popover(arrowEdge:)` convention: `.bottom`
/// places the popover below the anchor, `.top` places it above, `.trailing` to the
/// right, and `.leading` to the left. When the preferred side overflows `visibleFrame`,
/// the popover flips to the opposite side and clamps inside the screen inset.
nonisolated enum TerminalPopoverLayout {
    /// Detached gap between anchor edge and square popover perimeter (`4pt`).
    static let defaultGap: CGFloat = Spacing.xs
    /// Minimum breathing room from the screen's `visibleFrame` edges (`8pt`).
    static let defaultScreenInset: CGFloat = Spacing.small

    static func frame(
        anchor: CGRect,
        contentSize: CGSize,
        preferredEdge: Edge,
        visibleFrame: CGRect,
        gap: CGFloat = defaultGap,
        screenInset: CGFloat = defaultScreenInset
    ) -> CGRect {
        let width = sanitizedDimension(contentSize.width)
        let height = sanitizedDimension(contentSize.height)
        let hasBounds = visibleFrame.width.isFinite && visibleFrame.height.isFinite
            && visibleFrame.width > 0 && visibleFrame.height > 0

        let safeFrame: CGRect
        if hasBounds {
            let dx = min(screenInset, visibleFrame.width / 4)
            let dy = min(screenInset, visibleFrame.height / 4)
            safeFrame = visibleFrame.insetBy(dx: dx, dy: dy)
        } else {
            safeFrame = .null
        }

        let origin: CGPoint
        switch preferredEdge {
        case .bottom:
            let y = resolveVertical(
                anchor: anchor, height: height, preferTop: false,
                safeFrame: safeFrame, hasBounds: hasBounds, gap: gap
            )
            let x = clamp(
                anchor.midX - width / 2,
                min: safeFrame.minX, max: safeFrame.maxX - width,
                enabled: hasBounds
            )
            origin = CGPoint(x: x, y: y)

        case .top:
            let y = resolveVertical(
                anchor: anchor, height: height, preferTop: true,
                safeFrame: safeFrame, hasBounds: hasBounds, gap: gap
            )
            let x = clamp(
                anchor.midX - width / 2,
                min: safeFrame.minX, max: safeFrame.maxX - width,
                enabled: hasBounds
            )
            origin = CGPoint(x: x, y: y)

        case .trailing:
            let x = resolveAxis(
                anchorMin: anchor.minX, anchorMax: anchor.maxX, extent: width,
                preferHigh: true, safeMin: safeFrame.minX, safeMax: safeFrame.maxX,
                hasBounds: hasBounds, gap: gap
            )
            let y = clamp(
                anchor.midY - height / 2,
                min: safeFrame.minY, max: safeFrame.maxY - height,
                enabled: hasBounds
            )
            origin = CGPoint(x: x, y: y)

        case .leading:
            let x = resolveAxis(
                anchorMin: anchor.minX, anchorMax: anchor.maxX, extent: width,
                preferHigh: false, safeMin: safeFrame.minX, safeMax: safeFrame.maxX,
                hasBounds: hasBounds, gap: gap
            )
            let y = clamp(
                anchor.midY - height / 2,
                min: safeFrame.minY, max: safeFrame.maxY - height,
                enabled: hasBounds
            )
            origin = CGPoint(x: x, y: y)
        }

        return CGRect(
            x: origin.x.rounded(),
            y: origin.y.rounded(),
            width: ceil(width),
            height: ceil(height)
        )
    }

    private static func resolveVertical(
        anchor: CGRect,
        height: CGFloat,
        preferTop: Bool,
        safeFrame: CGRect,
        hasBounds: Bool,
        gap: CGFloat
    ) -> CGFloat {
        resolveAxis(
            anchorMin: anchor.minY,
            anchorMax: anchor.maxY,
            extent: height,
            preferHigh: preferTop,
            safeMin: safeFrame.minY,
            safeMax: safeFrame.maxY,
            hasBounds: hasBounds,
            gap: gap
        )
    }

    private static func resolveAxis(
        anchorMin: CGFloat,
        anchorMax: CGFloat,
        extent: CGFloat,
        preferHigh: Bool,
        safeMin: CGFloat,
        safeMax: CGFloat,
        hasBounds: Bool,
        gap: CGFloat
    ) -> CGFloat {
        let lowOrigin = anchorMin - gap - extent
        let highOrigin = anchorMax + gap
        guard hasBounds else { return preferHigh ? highOrigin : lowOrigin }

        let fitsLow = lowOrigin >= safeMin
        let fitsHigh = highOrigin + extent <= safeMax
        let roomHigh = safeMax - highOrigin
        let roomLow = (anchorMin - gap) - safeMin
        let chosen = preferHigh
            ? pickAxisOrigin(primary: highOrigin, secondary: lowOrigin, fitsPrimary: fitsHigh, fitsSecondary: fitsLow, primaryRoom: roomHigh, secondaryRoom: roomLow)
            : pickAxisOrigin(primary: lowOrigin, secondary: highOrigin, fitsPrimary: fitsLow, fitsSecondary: fitsHigh, primaryRoom: roomLow, secondaryRoom: roomHigh)
        return clamp(chosen, min: safeMin, max: safeMax - extent, enabled: true)
    }

    private static func pickAxisOrigin(
        primary: CGFloat,
        secondary: CGFloat,
        fitsPrimary: Bool,
        fitsSecondary: Bool,
        primaryRoom: CGFloat,
        secondaryRoom: CGFloat
    ) -> CGFloat {
        if fitsPrimary { return primary }
        if fitsSecondary { return secondary }
        return primaryRoom >= secondaryRoom ? primary : secondary
    }

    private static func sanitizedDimension(_ value: CGFloat) -> CGFloat {
        guard value.isFinite, value > 0 else { return 1 }
        return value
    }

    private static func clamp(_ value: CGFloat, min lower: CGFloat, max upper: CGFloat, enabled: Bool) -> CGFloat {
        guard enabled else { return value }
        if upper < lower { return lower }
        return Swift.min(Swift.max(value, lower), upper)
    }
}

// MARK: - Square Popover Chrome

/// Sharp-cornered (`CornerRadius.tile` = `0pt`) popover surface: opaque `Colors.surfaceElevated`
/// fill with a `1pt` `Colors.borderStrong` perimeter stroke and zero arrow bubble.
///
/// Deliberately avoids `.clipShape` and AppKit `layer.cornerRadius + masksToBounds` so nested
/// `NSScrollView` / `TextEditor` content never incurs an offscreen GPU mask pass (CLAUDE.md #50).
/// Live popovers cast a native AppKit window shadow via `TerminalPopoverPanel.hasShadow`;
/// in-canvas previews pass `showsPreviewShadow: true` for equivalent elevation.
struct TerminalPopoverChrome<Content: View>: View {
    var showsPreviewShadow: Bool = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .fixedSize()
            .background(Colors.surfaceElevated)
            .overlay {
                Rectangle()
                    .strokeBorder(Colors.borderStrong, lineWidth: 1)
            }
            .shadow(showsPreviewShadow ? .elevated : .card)
    }
}

// MARK: - AppKit Panel

/// Borderless, non-activating `NSPanel` hosting square `TerminalPopover` content.
///
/// - `canBecomeKey = true` allows interactive `TextField` / `TextEditor` focus inside popovers
///   (`ModelQuickPicker`, `SkillsPickerButton`, `WorkFolderSettingsView`).
/// - `canBecomeMain = false` keeps the parent document/settings window as `mainWindow`.
/// - `styleMask` includes `.nonactivatingPanel` so popovers work inside floating panels such
///   as `QuickCapturePanel` without stealing app activation.
/// - `isOpaque = false` + `backgroundColor = .clear` + `hasShadow = true` casts an AppKit
///   shadow directly from the opaque square `TerminalPopoverChrome` surface without masking.
final class TerminalPopoverPanel: NSPanel {
    /// Invoked when Escape (`cancelOperation` or `keyDown` keyCode 53) dismisses the popover.
    var onDismissRequested: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        isMovable = false
        isMovableByWindowBackground = false
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onDismissRequested?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onDismissRequested?()
            return
        }
        super.keyDown(with: event)
    }

    /// Returns `true` when `candidate` is `root` or any nested descendant in `root.childWindows`.
    /// Prevents clicking inside a nested popover (e.g. `InfoTip` inside `promptPopoverContent`)
    /// from dismissing its parent popover.
    static func isWindow(_ candidate: NSWindow?, inSubtreeOf root: NSWindow) -> Bool {
        guard let candidate else { return false }
        if candidate === root { return true }
        for child in root.childWindows ?? [] {
            if isWindow(candidate, inSubtreeOf: child) { return true }
        }
        return false
    }

    /// Returns `true` when `root` currently owns at least one nested `TerminalPopoverPanel`.
    static func hasChildPopover(in root: NSWindow) -> Bool {
        for child in root.childWindows ?? [] {
            if child is TerminalPopoverPanel || hasChildPopover(in: child) {
                return true
            }
        }
        return false
    }

    /// Returns `true` when `window` is the shared QuickLook preview panel so opening QuickLook
    /// from a popover row does not treat QuickLook clicks as outside dismissal.
    static func isQuickLookPanel(_ window: NSWindow?) -> Bool {
        guard let window, QLPreviewPanel.sharedPreviewPanelExists() else { return false }
        return window === QLPreviewPanel.shared()
    }

    /// Returns `true` when `point` (in screen coordinates) falls inside `root` or any visible
    /// descendant window in `root.childWindows`.
    static func containsScreenPoint(_ point: CGPoint, inSubtreeOf root: NSWindow) -> Bool {
        if root.isVisible, root.frame.contains(point) { return true }
        for child in root.childWindows ?? [] {
            if containsScreenPoint(point, inSubtreeOf: child) { return true }
        }
        return false
    }
}

// MARK: - SwiftUI Presentation Modifier

extension View {
    /// Presents a sharp-cornered (`0pt`) terminal popover anchored to this view.
    ///
    /// Drop-in replacement for SwiftUI's native `.popover(isPresented:arrowEdge:content:)`
    /// that removes macOS's speech-bubble arrow and Liquid Glass rounded corners while
    /// preserving screen-edge flipping, multi-monitor clamping, dynamic content resizing,
    /// `TextField`/`TextEditor` focus, Escape dismissal, and nested popovers.
    func terminalPopover<Content: View>(
        isPresented: Binding<Bool>,
        arrowEdge: Edge = .bottom,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        modifier(TerminalPopoverModifier(
            isPresented: isPresented,
            arrowEdge: arrowEdge,
            popoverContent: content
        ))
    }
}

private struct TerminalPopoverModifier<PopoverContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    let arrowEdge: Edge
    let popoverContent: () -> PopoverContent

    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        // Attached via `.overlay` (never a ViewBuilder `.background`) with a non-focusable,
        // hit-test-transparent NSView probe so ancestors of `NSScrollView`-backed editors
        // stay compliant with CLAUDE.md #50.
        content.overlay {
            TerminalPopoverAnchor(
                isPresented: $isPresented,
                arrowEdge: arrowEdge,
                colorScheme: colorScheme,
                contentBuilder: popoverContent
            )
            .allowsHitTesting(false)
        }
    }
}

private struct TerminalPopoverHostView<Content: View>: View {
    let content: Content
    let colorScheme: ColorScheme
    let onSizeChange: (CGSize) -> Void

    var body: some View {
        TerminalPopoverChrome {
            content
        }
        .preferredColorScheme(colorScheme)
        .fontDesign(.monospaced)
        .tint(Colors.accent)
        .toggleStyle(.terminal)
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { newSize in
            onSizeChange(newSize)
        }
    }
}

final class TerminalPopoverAnchorNSView: NSView {
    var onWindowChange: ((NSWindow?) -> Void)?
    var onLayoutChange: (() -> Void)?

    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChange?(window)
    }

    override func layout() {
        super.layout()
        onLayoutChange?()
    }
}

struct TerminalPopoverAnchor<PopoverContent: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let arrowEdge: Edge
    let colorScheme: ColorScheme
    let contentBuilder: () -> PopoverContent

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> TerminalPopoverAnchorNSView {
        let view = TerminalPopoverAnchorNSView(frame: .zero)
        let coordinator = context.coordinator
        coordinator.anchorView = view
        view.onWindowChange = { [weak coordinator] window in
            coordinator?.handleWindowChange(window)
        }
        view.onLayoutChange = { [weak coordinator] in
            coordinator?.handleAnchorLayoutChange()
        }
        return view
    }

    func updateNSView(_ nsView: TerminalPopoverAnchorNSView, context: Context) {
        context.coordinator.sync(
            isPresented: $isPresented,
            arrowEdge: arrowEdge,
            colorScheme: colorScheme,
            contentBuilder: contentBuilder,
            anchorView: nsView
        )
    }

    static func dismantleNSView(_ nsView: TerminalPopoverAnchorNSView, coordinator: Coordinator) {
        nsView.onWindowChange = nil
        nsView.onLayoutChange = nil
        coordinator.tearDown()
    }

    final class Coordinator {
        weak var anchorView: NSView?
        private var isPresentedBinding: Binding<Bool>?
        private var arrowEdge: Edge = .bottom
        private var colorScheme: ColorScheme = .dark
        private var contentBuilder: (() -> PopoverContent)?

        private(set) var panel: TerminalPopoverPanel?
        private var hostingView: NSHostingView<TerminalPopoverHostView<PopoverContent>>?
        private(set) weak var parentWindow: NSWindow?
        private var localMonitor: Any?
        private var globalMonitor: Any?
        private var observers: [NSObjectProtocol] = []
        private(set) var lastMeasuredSize: CGSize = .zero
        private var lastAnchorScreenRect: CGRect = .zero
        private var isDismissing = false

        func sync(
            isPresented: Binding<Bool>,
            arrowEdge: Edge,
            colorScheme: ColorScheme,
            contentBuilder: @escaping () -> PopoverContent,
            anchorView: NSView
        ) {
            self.anchorView = anchorView
            self.isPresentedBinding = isPresented
            self.arrowEdge = arrowEdge
            self.colorScheme = colorScheme
            self.contentBuilder = contentBuilder

            if isPresented.wrappedValue {
                if panel != nil {
                    updateOpenPanel()
                } else if anchorView.window != nil {
                    present(from: anchorView)
                }
            } else {
                tearDown()
            }
        }

        func handleWindowChange(_ window: NSWindow?) {
            guard let window else {
                tearDown()
                return
            }
            if isPresentedBinding?.wrappedValue == true, panel == nil, let anchorView {
                present(from: anchorView)
            } else if panel != nil, parentWindow !== window {
                tearDown()
                if isPresentedBinding?.wrappedValue == true, let anchorView {
                    present(from: anchorView)
                }
            }
        }

        func handleAnchorLayoutChange() {
            guard panel != nil, let anchorView, let parentWindow = anchorView.window else { return }
            let screenRect = anchorScreenRect(for: anchorView, in: parentWindow)
            if abs(screenRect.minX - lastAnchorScreenRect.minX) > 0.5
                || abs(screenRect.minY - lastAnchorScreenRect.minY) > 0.5
                || abs(screenRect.width - lastAnchorScreenRect.width) > 0.5
                || abs(screenRect.height - lastAnchorScreenRect.height) > 0.5
            {
                reposition()
            }
        }

        private func makeHostView() -> TerminalPopoverHostView<PopoverContent>? {
            guard let contentBuilder else { return nil }
            return TerminalPopoverHostView(
                content: contentBuilder(),
                colorScheme: colorScheme,
                onSizeChange: { [weak self] size in
                    self?.handleContentSizeChange(size)
                }
            )
        }

        func present(from anchorView: NSView) {
            guard panel == nil,
                  let parentWindow = anchorView.window,
                  let hostView = makeHostView()
            else { return }

            let hosting = NSHostingView(rootView: hostView)
            hosting.sizingOptions = [.intrinsicContentSize]
            hosting.layoutSubtreeIfNeeded()

            let fitting = hosting.fittingSize
            let initialSize = CGSize(
                width: (fitting.width.isFinite && fitting.width > 1) ? fitting.width : 240,
                height: (fitting.height.isFinite && fitting.height > 1) ? fitting.height : 120
            )
            let anchorRect = anchorScreenRect(for: anchorView, in: parentWindow)
            let screenFrame = visibleFrame(for: anchorRect, parentWindow: parentWindow)
            let frame = TerminalPopoverLayout.frame(
                anchor: anchorRect,
                contentSize: initialSize,
                preferredEdge: arrowEdge,
                visibleFrame: screenFrame
            )

            let popoverPanel = TerminalPopoverPanel(contentRect: frame)
            popoverPanel.appearance = parentWindow.effectiveAppearance
            popoverPanel.contentView = hosting
            popoverPanel.onDismissRequested = { [weak self] in
                self?.dismissFromAppKit()
            }

            self.panel = popoverPanel
            self.hostingView = hosting
            self.parentWindow = parentWindow
            self.lastMeasuredSize = initialSize
            self.lastAnchorScreenRect = anchorRect

            parentWindow.addChildWindow(popoverPanel, ordered: .above)
            popoverPanel.orderFront(nil)
            installMonitorsAndObservers(parentWindow: parentWindow)
        }

        func updateOpenPanel() {
            guard let panel, let hostingView, let hostView = makeHostView() else { return }
            hostingView.rootView = hostView
            if let parentWindow = anchorView?.window ?? self.parentWindow {
                panel.appearance = parentWindow.effectiveAppearance
            }
            reposition()
        }

        func handleContentSizeChange(_ newSize: CGSize) {
            guard panel != nil,
                  newSize.width.isFinite, newSize.height.isFinite,
                  newSize.width > 0, newSize.height > 0
            else { return }
            guard abs(newSize.width - lastMeasuredSize.width) > 0.5
                || abs(newSize.height - lastMeasuredSize.height) > 0.5
            else { return }
            lastMeasuredSize = newSize
            reposition()
        }

        func reposition() {
            guard let panel,
                  let anchorView,
                  let parentWindow = anchorView.window ?? self.parentWindow
            else { return }
            let anchorRect = anchorScreenRect(for: anchorView, in: parentWindow)
            let screenFrame = visibleFrame(for: anchorRect, parentWindow: parentWindow)
            let targetSize = (lastMeasuredSize.width > 1 && lastMeasuredSize.height > 1)
                ? lastMeasuredSize
                : panel.frame.size
            let newFrame = TerminalPopoverLayout.frame(
                anchor: anchorRect,
                contentSize: targetSize,
                preferredEdge: arrowEdge,
                visibleFrame: screenFrame
            )
            lastAnchorScreenRect = anchorRect
            if panel.frame != newFrame {
                panel.setFrame(newFrame, display: true)
            }
        }

        private func installMonitorsAndObservers(parentWindow: NSWindow) {
            let clickMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            installEventMonitors(clickMask: clickMask)
            installWindowObservers(parentWindow: parentWindow)
        }

        func installEventMonitors(clickMask: NSEvent.EventTypeMask) {
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: clickMask.union(.keyDown)) { [weak self] event in
                guard let self, let activePanel = self.panel else { return event }
                return self.handleLocalEvent(event, activePanel: activePanel)
            }
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: clickMask) { [weak self] _ in
                self?.handleGlobalClick(at: NSEvent.mouseLocation)
            }
        }

        func handleGlobalClick(at screenPoint: CGPoint) {
            guard let activePanel = panel else { return }
            if TerminalPopoverPanel.containsScreenPoint(screenPoint, inSubtreeOf: activePanel) {
                return
            }
            dismissFromAppKit()
        }

        func handleLocalEvent(_ event: NSEvent, activePanel: TerminalPopoverPanel) -> NSEvent? {
            if event.type == .keyDown {
                if event.keyCode == 53, !TerminalPopoverPanel.hasChildPopover(in: activePanel) {
                    dismissFromAppKit()
                    return nil
                }
                return event
            }
            if TerminalPopoverPanel.isWindow(event.window, inSubtreeOf: activePanel)
                || TerminalPopoverPanel.isQuickLookPanel(event.window)
            {
                return event
            }
            let clickedAnchor = isClickOnAnchor(event)
            dismissFromAppKit()
            return clickedAnchor ? nil : event
        }

        private func isClickOnAnchor(_ event: NSEvent) -> Bool {
            guard event.window === parentWindow, let anchorView else { return false }
            let point = anchorView.convert(event.locationInWindow, from: nil)
            return anchorView.bounds.contains(point)
        }

        func installWindowObservers(parentWindow: NSWindow) {
            let center = NotificationCenter.default
            let dismissNames: [Notification.Name] = [
                NSWindow.willCloseNotification,
                NSWindow.willMiniaturizeNotification,
            ]
            for name in dismissNames {
                observers.append(center.addObserver(forName: name, object: parentWindow, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.dismissFromAppKit() }
                })
            }
            let repositionNames: [Notification.Name] = [
                NSWindow.didMoveNotification,
                NSWindow.didResizeNotification,
            ]
            for name in repositionNames {
                observers.append(center.addObserver(forName: name, object: parentWindow, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.reposition() }
                })
            }
            // Floating non-activating panels (QuickCapturePanel) stay open across app switches;
            // standard app windows dismiss popovers when deactivated or when another main window takes over.
            if !parentWindow.styleMask.contains(.nonactivatingPanel) {
                installActivationDismissObservers(parentWindow: parentWindow, center: center)
            }
        }

        func installActivationDismissObservers(parentWindow: NSWindow, center: NotificationCenter) {
            observers.append(center.addObserver(
                forName: NSWindow.didResignMainNotification,
                object: parentWindow,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let activePanel = self.panel else { return }
                    if !TerminalPopoverPanel.isWindow(NSApp.keyWindow, inSubtreeOf: activePanel)
                        && !TerminalPopoverPanel.isQuickLookPanel(NSApp.keyWindow)
                    {
                        self.dismissFromAppKit()
                    }
                }
            })
            observers.append(center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: NSApp,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismissFromAppKit() }
            })
        }

        func dismissFromAppKit() {
            guard !isDismissing else { return }
            isDismissing = true
            defer { isDismissing = false }

            tearDown()
            if isPresentedBinding?.wrappedValue == true {
                isPresentedBinding?.wrappedValue = false
            }
        }

        func tearDown() {
            removeEventMonitors()
            removeObservers()
            closePanel()
            hostingView = nil
            parentWindow = nil
            lastMeasuredSize = .zero
            lastAnchorScreenRect = .zero
        }

        private func removeEventMonitors() {
            if let localMonitor {
                NSEvent.removeMonitor(localMonitor)
                self.localMonitor = nil
            }
            if let globalMonitor {
                NSEvent.removeMonitor(globalMonitor)
                self.globalMonitor = nil
            }
        }

        private func removeObservers() {
            guard !observers.isEmpty else { return }
            let center = NotificationCenter.default
            for observer in observers {
                center.removeObserver(observer)
            }
            observers.removeAll()
        }

        private func closePanel() {
            guard let panel else { return }
            panel.onDismissRequested = nil
            dismissChildPopovers(of: panel)
            panel.parent?.removeChildWindow(panel)
            parentWindow?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
            self.panel = nil
        }

        private func dismissChildPopovers(of panel: TerminalPopoverPanel) {
            // Dismiss any nested child popovers (e.g. InfoTip inside promptPopoverContent) first.
            for child in panel.childWindows ?? [] {
                guard let childPopover = child as? TerminalPopoverPanel else { continue }
                childPopover.onDismissRequested?()
                if childPopover.parent === panel {
                    panel.removeChildWindow(childPopover)
                }
                childPopover.orderOut(nil)
            }
        }

        private func anchorScreenRect(for view: NSView, in window: NSWindow) -> CGRect {
            let rectInWindow = view.convert(view.bounds, to: nil)
            return window.convertToScreen(rectInWindow)
        }

        func visibleFrame(for anchorRect: CGRect, parentWindow: NSWindow) -> CGRect {
            if let screen = parentWindow.screen {
                return screen.visibleFrame
            }
            let center = CGPoint(x: anchorRect.midX, y: anchorRect.midY)
            if let matching = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return matching.visibleFrame
            }
            return NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        }
    }
}

// MARK: - Previews

#if DEBUG
// periphery:ignore - used in #Preview macros below
private struct TerminalPopoverGalleryPreview: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.large) {
            // Top bar overflow popover (More Actions) anchored below the `⋯` icon cell.
            VStack(alignment: .trailing, spacing: Spacing.xs) {
                HStack(spacing: Spacing.small) {
                    Button("pause") {}
                        .buttonStyle(.terminalSecondary)
                        .fixedSize()
                    NavbarActionsCluster {
                        Button {} label: { Label("Automation", systemImage: "arrow.triangle.2.circlepath") }
                        Button {} label: { Label("More", systemImage: "ellipsis") }
                        Button {} label: { Label("Side Panel", systemImage: "sidebar.right") }
                    }
                }
                .padding(.horizontal, Spacing.small)
                .frame(height: 38)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .background(Colors.surfacePrimary)
                .overlay(alignment: .bottom) { TerminalDivider() }

                TerminalPopoverChrome(showsPreviewShadow: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        previewActionRow("New Run", icon: "arrow.counterclockwise")
                        TerminalDivider()
                        previewActionRow("Switch Team", icon: "person.2.badge.gearshape", trailingChevron: true)
                        TerminalDivider()
                        previewActionRow("Run History", icon: "clock.arrow.circlepath", trailingChevron: true)
                        TerminalDivider()
                        previewActionRow("Conversation Log", icon: "text.bubble")
                        previewActionRow("Network Log", icon: "network")
                        TerminalDivider()
                        previewActionRow("Save Team...", icon: "square.and.arrow.down")
                    }
                    .frame(width: 264)
                }
                .padding(.trailing, Spacing.small)
            }

            // InfoTip + ModelQuickPicker square popovers side by side.
            HStack(alignment: .top, spacing: Spacing.large) {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    HStack(spacing: Spacing.xs) {
                        Text("Max tool output")
                            .font(Typography.termSm)
                            .foregroundStyle(Colors.textPrimary)
                        Image(systemName: "info.circle")
                            .font(Typography.termXs)
                            .foregroundStyle(Colors.accent)
                    }

                    TerminalPopoverChrome(showsPreviewShadow: true) {
                        Text("Caps `read_file` responses to keep prompt context lean.\n\nSet to `0` for unlimited reads.")
                            .font(Typography.termSm)
                            .lineSpacing(2)
                            .foregroundStyle(Colors.textPrimary)
                            .frame(width: 240, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(Spacing.medium)
                    }
                }

                VStack(alignment: .leading, spacing: Spacing.xs) {
                    TerminalPopoverChrome(showsPreviewShadow: true) {
                        VStack(alignment: .leading, spacing: Spacing.small) {
                            HStack(spacing: Spacing.xs) {
                                Text("Search models...")
                                    .font(Typography.termSm)
                                    .foregroundStyle(Colors.textSecondary)
                                    .padding(.horizontal, Spacing.small)
                                    .padding(.vertical, Spacing.xs)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Colors.surfacePrimary)
                                    .overlay {
                                        Rectangle()
                                            .strokeBorder(Colors.borderSubtle, lineWidth: 1)
                                    }
                                Image(systemName: "arrow.clockwise")
                                    .font(Typography.termXs)
                                    .foregroundStyle(Colors.textSecondary)
                            }
                            TerminalDivider()
                            previewModelRow("qwen3-coder-30b-a3b", selected: true)
                            previewModelRow("llama-3.3-70b-instruct", selected: false)
                            previewModelRow("deepseek-r1-distill-32b", selected: false)
                        }
                        .padding(Spacing.medium)
                        .frame(width: 280)
                    }

                    HStack(spacing: Spacing.xxs) {
                        Text("qwen3-coder-30b-a3b")
                            .font(Typography.termXs)
                            .foregroundStyle(Colors.textPrimary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(Typography.term2xs.weight(.semibold))
                            .lineLimit(1)
                            .foregroundStyle(Colors.textSecondary)
                    }
                    .padding(.horizontal, Spacing.xs)
                    .padding(.vertical, Spacing.xxs)
                    .background(Colors.surfaceHover)
                }
            }
        }
        .padding(Spacing.large)
        .frame(width: 600)
        .background(Colors.surfaceBackground)
        .fontDesign(.monospaced)
    }

    private func previewActionRow(_ title: String, icon: String, trailingChevron: Bool = false) -> some View {
        HStack(spacing: Spacing.small) {
            Image(systemName: icon)
                .font(Typography.termSm)
                .foregroundStyle(Colors.textSecondary)
                .frame(width: 16)
            Text(title)
                .font(Typography.termSm)
                .foregroundStyle(Colors.textPrimary)
                .lineLimit(1)
            Spacer(minLength: Spacing.small)
            if trailingChevron {
                Image(systemName: "chevron.right")
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
            }
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.small)
    }

    private func previewModelRow(_ name: String, selected: Bool) -> some View {
        HStack(spacing: Spacing.xs) {
            Text(selected ? "▸" : " ")
                .font(Typography.termXs)
                .foregroundStyle(Colors.accent)
            Text(name)
                .font(Typography.termXs)
                .foregroundStyle(selected ? Colors.accent : Colors.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.xs)
        .padding(.vertical, Spacing.xxs)
        .background(selected ? Colors.accentTint : Color.clear)
    }
}

#Preview("Terminal Popovers — Dark") {
    let _ = PreviewFixtures.applyTheme(.terminal)
    TerminalPopoverGalleryPreview()
        .preferredColorScheme(.dark)
}

#Preview("Terminal Popovers — Blush") {
    let _ = PreviewFixtures.applyTheme(.blush)
    TerminalPopoverGalleryPreview()
        .preferredColorScheme(.light)
}
#endif
