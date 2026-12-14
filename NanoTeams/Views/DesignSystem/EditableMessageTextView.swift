import AppKit
import SwiftUI

/// Bounded-height multi-line editor backed by `NSScrollView + NSTextView`.
///
/// Pure rendering primitive: emits a raw return-key signal via
/// `onReturnKey` and bridges first-responder transitions through
/// `$isFocused`. Submit semantics belong to the caller.
///
/// NSTextView calls `scrollRangeToVisible(selectedRange())` natively on
/// every selection / text change — the caret stays visible regardless of
/// where the user is editing. SwiftUI's `TextField(axis: .vertical)`
/// exposes no caret coordinates, so a bounded-height SwiftUI host can't
/// achieve the same effect without per-character offsets.
struct EditableMessageTextView: NSViewRepresentable {

    @Binding var text: String

    /// AppKit first-responder → SwiftUI bridge. Updated through the
    /// Coordinator's idempotent setter on responder-chain transitions.
    @Binding var isFocused: Bool

    let placeholder: String
    let maxHeight: CGFloat
    /// Minimum visible line count when the field is empty. Clamped to
    /// at least one line so an empty field doesn't collapse.
    let minLineCount: Int
    let autofocusOnAppear: Bool

    /// Return `true` to consume the Return key (caller handled it —
    /// submit / no-op). Return `false` to let `NSTextView` insert a
    /// newline at the caret natively.
    let onReturnKey: (_ hasShift: Bool, _ hasCommand: Bool) -> Bool

    /// Locks manual input while the "improve prompt" stream writes into the
    /// binding (defaulted + declared last so existing call sites — which pass
    /// `onReturnKey` as the final argument — are untouched). Enforced at the
    /// `EditableNSTextView.shouldChangeText` funnel — see its doc.
    var isInputLocked: Bool = false

    /// Read so SwiftUI re-invokes `updateNSView` on a theme switch; `ThemeStampLatch` is what
    /// keeps the resulting stamp from running at streaming rate.
    @AppStorage(UserDefaultsKeys.activeTheme)
    private var activeThemeRaw: String = Theme.defaultTheme.rawValue

    // Monospaced system font (SF Mono) — pinned at the AppKit boundary so the
    // composer's typed text stays on the same mono grid as the rest of the DS
    // (DS "Mono everywhere" rule). SwiftUI's `.fontDesign(.monospaced)` does
    // NOT route into `NSTextView` — same crossing as `SelectableMessageText`.
    static let defaultFont: NSFont = .monospacedSystemFont(
        ofSize: NSFont.systemFontSize,
        weight: .regular
    )

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        return wire(coordinator: context.coordinator)
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        applyUpdate(to: scrollView, coordinator: context.coordinator)
    }

    /// Shared body for production `updateNSView` and the `#if DEBUG` test seam
    /// below; both delegate here. Mirrors the `wire(coordinator:)` /
    /// `computeSize(proposal:nsView:coordinator:)` split already in this file.
    @MainActor
    private func applyUpdate(to scrollView: NSScrollView, coordinator: Coordinator) {
        guard let textView = scrollView.documentView as? EditableNSTextView else {
            assertionFailure("scrollView.documentView is not EditableNSTextView — only makeNSView constructs the view")
            return
        }
        // Re-bind every render: SwiftUI rebuilds the representable
        // struct on every parent update, so the closures we captured may
        // have re-pointed.
        coordinator.configure(
            textBinding: $text,
            isFocusedBinding: $isFocused,
            onReturnKey: onReturnKey
        )
        // Assigning this is what keeps the on-screen hint honest — the property's
        // own `didSet` requests the repaint (see `EditableNSTextView`).
        textView.placeholderText = placeholder
        // Clear the undo stack on unlock: the improve stream wrote via
        // `.string =`, which doesn't register undo actions, so a Cmd+Z after
        // a stream would surface incoherent partial states. The Revert button
        // is the sanctioned undo for an improve.
        if textView.isInputLocked && !isInputLocked {
            textView.undoManager?.removeAllActions()
        }
        textView.isInputLocked = isInputLocked
        // AppKit caches resolved NSColors per NSAppearance, so a same-scheme palette swap
        // (Terminal → OLED) never invalidates it on its own. The latch keeps this off the
        // streaming-rate path — see `ThemeStampLatch`.
        if coordinator.themeLatch.shouldStamp(activeThemeRaw) {
            InputSurface.stamp(scrollView: scrollView, textView: textView, density: .editor)
            // The placeholder run is drawn with a themed colour in `draw(_:)`.
            textView.needsDisplay = true
        }
        coordinator.applyText(text, to: textView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        return computeSize(proposal: proposal, nsView: nsView, coordinator: context.coordinator)
    }

    /// Shared body for production `sizeThatFits` and the `#if DEBUG`
    /// test seam; both delegate here.
    @MainActor
    private func computeSize(proposal: ProposedViewSize, nsView: NSScrollView, coordinator: Coordinator) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        guard let textView = nsView.documentView as? EditableNSTextView else {
            assertionFailure("scrollView.documentView is not EditableNSTextView — only makeNSView constructs the view")
            return nil
        }
        guard let storage = textView.textStorage else { return nil }
        let insetX = textView.textContainerInset.width * 2
        let insetY = textView.textContainerInset.height * 2
        let interior = width - insetX
        // Pathological proposal — the cache key would otherwise store a
        // zero-width entry that legitimate later proposals at width 0
        // would hit incorrectly. Fall back to intrinsic.
        guard interior > 0 else { return nil }
        // Persistent measure-cache: never mutates the live container, so
        // a speculative SwiftUI proposal can't leave the editor at a
        // stale width.
        let usedHeight = coordinator.measureCache.measure(
            textStorage: storage,
            width: interior
        )
        let font = textView.font ?? Self.defaultFont
        let minHeight = Self.height(lines: minLineCount, font: font)
        let naturalHeight = max(usedHeight + insetY, minHeight)
        let clamped: CGFloat
        if naturalHeight > maxHeight {
            let actualLineHeight = textView.layoutManager?.defaultLineHeight(for: font)
                ?? (font.ascender - font.descender + 2)
            clamped = Self.snappedOverflowHeight(
                maxHeight: maxHeight,
                minLineCount: minLineCount,
                lineHeight: actualLineHeight,
                topInset: textView.textContainerInset.height
            )
        } else {
            clamped = naturalHeight
        }
        return CGSize(width: width, height: clamped)
    }

    /// The height this editor occupies at exactly `lines` lines, `.editor` insets included.
    ///
    /// The same arithmetic `computeSize` floors an empty field with, exposed because a caller can
    /// need it as a CEILING: a bounded field whose cap is a line count (the questionnaire's
    /// free-text answer, four lines) has no pane to derive points from, and the alternative is a
    /// rounded number at the call site that stops matching the font on the next type change.
    /// One home for one fact (CLAUDE.md #55).
    ///
    /// `+ 2` is `NSLayoutManager`'s default line spacing for this stack, and the inset is counted
    /// on both edges — this is a BOX height, not a text height.
    static func height(lines: Int) -> CGFloat { height(lines: lines, font: defaultFont) }

    /// Same, for a caller that already holds the text view's font.
    ///
    /// `font` carries no default argument on purpose: `defaultFont` is a `static` of this
    /// `@MainActor` type, and a default-argument expression is evaluated NONISOLATED under Swift
    /// 5 — which the public mirror still builds this target with (`DefaultArgumentIsolationPinTests`).
    nonisolated static func height(lines: Int, font: NSFont) -> CGFloat {
        let lineHeight = font.ascender - font.descender + 2
        return lineHeight * CGFloat(max(lines, 1))
            + InputSurface.Density.editor.verticalInset * 2
    }

    /// Snaps an overflowing viewport height down to `topInset + wholeLines * lineHeight`
    /// so line `wholeLines + 1` begins strictly below the clip rect instead of slicing
    /// mid-glyph. The bottom `textContainerInset` lives at the end of the document, not
    /// pinned to the viewport bottom, so including a second inset while overflowing would
    /// expose the top ascenders of the next line at `origin.y == 0`.
    nonisolated static func snappedOverflowHeight(
        maxHeight: CGFloat,
        minLineCount: Int,
        lineHeight: CGFloat,
        topInset: CGFloat
    ) -> CGFloat {
        guard maxHeight.isFinite, lineHeight > 0 else { return maxHeight }
        let availableForLines = max(0, maxHeight - topInset)
        let wholeLines = Int(floor(availableForLines / lineHeight))
        let minimumLines = max(minLineCount, 1)
        let fittingLines = wholeLines >= minimumLines ? wholeLines : max(1, wholeLines)
        let snapped = topInset + floor(lineHeight * CGFloat(fittingLines))
        return min(snapped, maxHeight)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        // Detach measure-LM so it doesn't outlive the textStorage.
        coordinator.measureCache.dismantle()
    }

    // MARK: - Builders

    private static func buildScrollView() -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none
        // Background flags are NOT set here — `InputSurface.stamp` owns every one of them, for
        // both editable representables, so the two cannot disagree the way they did until
        // 2026-08-24 (this one painted nothing, PromptTemplateEditor painted the CARD surface).
        return scrollView
    }

    private static func buildTextView() -> EditableNSTextView {
        // Hand-built TextKit 1 stack — convenience `NSTextView()` may opt
        // into TextKit 2 (nil `layoutManager`), which silently breaks
        // placeholder drawing and height measurement.
        let container = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        container.widthTracksTextView = true

        let layoutManager = NSLayoutManager()
        layoutManager.addTextContainer(container)

        let storage = NSTextStorage()
        storage.addLayoutManager(layoutManager)

        let textView = EditableNSTextView(frame: .zero, textContainer: container)
        textView.isEditable = true
        textView.isSelectable = true
        textView.isFieldEditor = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = defaultFont
        // `drawsBackground`, `textColor`, `insertionPointColor`, `textContainerInset` and the
        // container's `lineFragmentPadding` are all stamped by `InputSurface.stamp`.
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        // Smart-substitutions corrupt programmatic edits coming from
        // dictation and from binding round-trips.
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        return textView
    }

    // MARK: - Wiring

    /// Shared construction body for `makeNSView` and the `#if DEBUG`
    /// test seam below. Builds the scroll-view + text-view pair, hands
    /// the coordinator its bindings and initial-text baseline, and wires
    /// the focus bridge. Kept private so the only public entry points
    /// remain `makeNSView` (SwiftUI lifecycle) and `testHooks_makeNSView`
    /// (test seam without `Context`).
    @MainActor
    private func wire(coordinator: Coordinator) -> NSScrollView {
        let scrollView = Self.buildScrollView()
        let textView = Self.buildTextView()
        textView.string = text
        textView.placeholderText = placeholder
        textView.isInputLocked = isInputLocked
        textView.delegate = coordinator

        coordinator.configure(
            textBinding: $text,
            isFocusedBinding: $isFocused,
            onReturnKey: onReturnKey
        )
        coordinator.absorbInitialText(text)

        textView.focusUpdateHandler = { [weak coordinator] focused in
            coordinator?.updateFocusBinding(focused)
        }
        textView.autofocusOnFirstWindow = autofocusOnAppear

        scrollView.documentView = textView
        InputSurface.stamp(scrollView: scrollView, textView: textView, density: .editor)
        _ = coordinator.themeLatch.shouldStamp(activeThemeRaw)
        return scrollView
    }

    // MARK: - Test seam

    #if DEBUG
    /// Mirrors `makeNSView` without a SwiftUI `Context`. Tests use this
    /// to exercise the wiring directly.
    @MainActor
    func testHooks_makeNSView(coordinator: Coordinator) -> NSScrollView {
        return wire(coordinator: coordinator)
    }

    /// Mirrors `sizeThatFits` without a SwiftUI `Context`. Tests use this
    /// to drive the size-computation path directly.
    @MainActor
    func testHooks_sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, coordinator: Coordinator) -> CGSize? {
        return computeSize(proposal: proposal, nsView: nsView, coordinator: coordinator)
    }

    /// Mirrors `updateNSView` without a SwiftUI `Context`. Tests use this to
    /// drive the per-render path — the one that has to keep re-applying the
    /// placeholder, since dropping that assignment silently re-freezes the hint.
    @MainActor
    func testHooks_updateNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        applyUpdate(to: scrollView, coordinator: coordinator)
    }
    #endif
}
