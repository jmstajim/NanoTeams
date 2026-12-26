import AppKit
import SwiftUI
import XCTest
@testable import NanoTeams

/// Behavioral tests for `PromptTemplateEditor.Coordinator` covering
/// debounced typed-placeholder conversion (`textDidChange`) and cursor insertion (`insertAtCursor`).
@MainActor
final class PromptTemplateEditorCoordinatorTests: XCTestCase {

    private var sut: PromptTemplateEditor.Coordinator!
    private var scrollView: NSScrollView!
    private var textView: NSTextView!
    private var templateText = ""
    private var pendingInsertion: String?

    private let placeholders: [(key: String, label: String, category: String)] = [
        (key: "roleName", label: "Role Name", category: "role"),
        (key: "taskBrief", label: "Task Brief", category: "context"),
    ]

    override func setUp() async throws {
        try await super.setUp()
        templateText = "Hello "
        pendingInsertion = nil
        let editor = PromptTemplateEditor(
            template: Binding(
                get: { [weak self] in self?.templateText ?? "" },
                set: { [weak self] newValue in self?.templateText = newValue }
            ),
            pendingInsertion: Binding(
                get: { [weak self] in self?.pendingInsertion },
                set: { [weak self] newValue in self?.pendingInsertion = newValue }
            ),
            placeholders: placeholders
        )
        sut = editor.makeCoordinator()
        scrollView = editor.testHooks_makeNSView(coordinator: sut)
        textView = scrollView.documentView as? NSTextView
    }

    override func tearDown() async throws {
        textView = nil
        scrollView = nil
        sut = nil
        try await super.tearDown()
    }

    func testInsertAtCursor_withKnownPlaceholder_insertsChipAttachmentAndSyncsBinding() async throws {
        let storage = try XCTUnwrap(textView.textStorage)
        textView.setSelectedRange(NSRange(location: storage.length, length: 0))

        sut.insertAtCursor("{roleName}", in: textView)

        XCTAssertEqual(templateText, "Hello {roleName}")
        XCTAssertEqual(textView.selectedRange().location, 7)
        let attachment = storage.attribute(.attachment, at: 6, effectiveRange: nil)
        XCTAssertNotNil(attachment)
    }

    func testInsertAtCursor_withPlainText_insertsLiteralTextAndSyncsBinding() async throws {
        let storage = try XCTUnwrap(textView.textStorage)
        textView.setSelectedRange(NSRange(location: storage.length, length: 0))

        sut.insertAtCursor("world!", in: textView)

        XCTAssertEqual(templateText, "Hello world!")
        let plain = PlaceholderParser.plainString(from: textView.attributedString())
        XCTAssertEqual(plain, "Hello world!")
    }

    func testTextDidChange_syncsImmediatelyResetsDebounceAndConvertsTypedPlaceholder() async throws {
        let storage = try XCTUnwrap(textView.textStorage)
        storage.replaceCharacters(
            in: NSRange(location: 0, length: storage.length),
            with: "Role: {roleName}"
        )

        sut.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        XCTAssertTrue(sut.isEditing)
        XCTAssertEqual(templateText, "Role: {roleName}")

        storage.replaceCharacters(
            in: NSRange(location: storage.length, length: 0),
            with: " / {taskBrief}"
        )
        sut.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        XCTAssertTrue(sut.isEditing)
        XCTAssertEqual(templateText, "Role: {roleName} / {taskBrief}")

        try await Task.sleep(for: .milliseconds(700))

        XCTAssertFalse(sut.isEditing)
        XCTAssertEqual(templateText, "Role: {roleName} / {taskBrief}")
        let firstAttachment = storage.attribute(.attachment, at: 6, effectiveRange: nil)
        XCTAssertNotNil(firstAttachment)
    }
}
