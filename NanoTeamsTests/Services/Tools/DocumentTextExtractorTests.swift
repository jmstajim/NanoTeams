import XCTest
import PDFKit

@testable import NanoTeams

final class DocumentTextExtractorTests: XCTestCase {
    private let fm = FileManager.default
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = fm.temporaryDirectory
            .appendingPathComponent("DocumentTextExtractorTests_\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try! fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir { try? fm.removeItem(at: tempDir) }
        tempDir = nil
        super.tearDown()
    }

    // MARK: - isSupported

    func testIsSupported_recognizesAllDocumentExtensions() {
        let supported = ["pdf", "docx", "doc", "rtf", "rtfd", "odt", "xlsx", "pptx"]
        for ext in supported {
            XCTAssertTrue(
                DocumentTextExtractor.isSupported(extension: ext),
                "Expected \(ext) to be supported"
            )
        }
    }

    func testIsSupported_caseInsensitive() {
        XCTAssertTrue(DocumentTextExtractor.isSupported(extension: "PDF"))
        XCTAssertTrue(DocumentTextExtractor.isSupported(extension: "Docx"))
    }

    func testIsSupported_rejectsUnsupportedExtensions() {
        // Source-code-like text formats (html/htm/xml/md/css/js/swift/py/json)
        // must NOT be claimed by the document extractor — callers read them as
        // raw UTF-8 so tags and syntax stay visible for editing.
        let unsupported = [
            "html", "htm", "xml", "md", "css", "js", "ts", "tsx",
            "swift", "py", "json", "txt", "png", "key", "pages", "",
        ]
        for ext in unsupported {
            XCTAssertFalse(
                DocumentTextExtractor.isSupported(extension: ext),
                "Expected \(ext) to NOT be supported"
            )
        }
    }

    // MARK: - extractText: nil for unsupported

    func testExtractText_returnsNilForUnsupportedExtension() {
        let textFile = tempDir.appendingPathComponent("hello.swift")
        try! "func main() {}".write(to: textFile, atomically: true, encoding: .utf8)
        XCTAssertNil(DocumentTextExtractor.extract(from: textFile)?.extractedText)
    }

    // MARK: - PDF Extraction

    func testExtractText_pdf_extractsText() {
        let pdfURL = createTestPDF(text: "Hello from PDF document")
        let result = DocumentTextExtractor.extract(from: pdfURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("Hello from PDF document"))
    }

    func testExtractText_pdf_emptyPDF_returnsFailureMessage() {
        // Create a PDF with no text (just an empty page)
        let pdfURL = tempDir.appendingPathComponent("empty.pdf")
        let pdfDoc = PDFDocument()
        let page = PDFPage()
        pdfDoc.insert(page, at: 0)
        pdfDoc.write(to: pdfURL)

        let outcome = DocumentTextExtractor.extract(from: pdfURL)
        XCTAssertNil(outcome?.extractedText, "an empty page yields no text")
        XCTAssertEqual(outcome?.reason, "PDF has no selectable text")
    }

    func testExtractText_pdf_missingFile_returnsFailureMessage() {
        let fakeURL = tempDir.appendingPathComponent("missing.pdf")
        guard let outcome = DocumentTextExtractor.extract(from: fakeURL) else {
            return XCTFail(".pdf is a supported extension and must resolve to a strategy")
        }
        guard case .failure = outcome else { return XCTFail("expected .failure, got \(outcome)") }
    }

    // MARK: - Process-lifetime cache (mtime+size keyed)

    /// Repeat-extract of the same unchanged document returns identical content —
    /// the second call should be a cache hit (process-lifetime `NSCache` keyed by
    /// path + mtime + size). This is the dominant performance win when `search`
    /// is invoked multiple times across a project containing PDFs / DOCX, where
    /// the first call costs ~80 ms of `PDFKit` text walking and the second
    /// returns the cached string in microseconds.
    func testExtractText_pdf_repeatedCallsOnUnchangedFile_returnIdenticalContent() {
        let pdfURL = createTestPDF(text: "Cached PDF body content")
        let first = DocumentTextExtractor.extract(from: pdfURL)?.extractedText
        let second = DocumentTextExtractor.extract(from: pdfURL)?.extractedText
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertEqual(first, second,
                       "Cache hit on unchanged file must return byte-identical content")
        XCTAssertTrue(first!.contains("Cached PDF body content"))
    }

    /// Failure messages MUST NOT be cached — a transient failure would
    /// otherwise pin a misleading "couldn't extract" reply for the rest of
    /// the process lifetime.
    func testExtractText_failureMessage_isNotCached() throws {
        let rtfURL = tempDir.appendingPathComponent("not-yet-created.rtf")
        // First call on a missing file — failure message expected, must NOT
        // poison the cache.
        let firstAttempt = DocumentTextExtractor.extract(from: rtfURL)
        guard case .failure = firstAttempt else {
            return XCTFail("First read on missing file must classify as .failure; got: \(String(describing: firstAttempt))")
        }

        // Now create the file with valid content and re-extract. If the
        // failure message had been cached, this would (incorrectly) return
        // the cached failure even though the file is now real and readable.
        let content = #"{\rtf1\ansi Now this file exists and is readable}"#
        try content.write(to: rtfURL, atomically: true, encoding: .utf8)

        let secondAttempt = DocumentTextExtractor.extract(from: rtfURL)?.extractedText
        XCTAssertEqual(
            secondAttempt?.contains("Now this file exists"), true,
            "After the file becomes readable, extraction must return real content rather than a cached failure. Got: \(String(describing: secondAttempt))"
        )
    }

    /// The twin of the test above, for the outcome it deliberately treats differently.
    ///
    /// An `.empty` verdict IS cached: unlike a transient failure it is a stable property of
    /// the bytes, and a folder of scanned PDFs otherwise re-runs PDFKit on every search. The
    /// key still has to notice a real change, so the safety half is what this pins — replace
    /// the scan with a text-bearing PDF and the next read must see it.
    func testExtract_emptyOutcome_isCachedButStillInvalidatedByAFileChange() throws {
        let url = tempDir.appendingPathComponent("scan.pdf")
        let blank = PDFDocument()
        blank.insert(PDFPage(), at: 0)
        XCTAssertTrue(blank.write(to: url))

        let first = DocumentTextExtractor.extract(from: url)
        guard case .empty(_, .wholeDocument) = first else {
            return XCTFail("a text-free PDF must classify as whole-document empty: \(String(describing: first))")
        }
        // A repeat read of the unchanged file returns the same verdict (cache hit or not,
        // the answer must not drift).
        guard case .empty = DocumentTextExtractor.extract(from: url) else {
            return XCTFail("repeat read must stay empty")
        }

        let withText = createTestPDF(text: "NOW THERE IS TEXT")
        try fm.removeItem(at: url)
        try fm.moveItem(at: withText, to: url)

        XCTAssertEqual(
            DocumentTextExtractor.extract(from: url)?.extractedText?.contains("NOW THERE IS TEXT"), true,
            "a cached emptiness must not survive the file being replaced"
        )
    }

    /// When the file changes on disk, the next extraction MUST miss the cache
    /// and re-extract — otherwise a `search` after an edit would silently return
    /// stale content and the LLM would act on old data. The cache key is
    /// `(path, mtime, size)`; this test rewrites the same RTF path with
    /// different content (different size) for an unambiguous miss signal.
    /// It moves BOTH halves of the key, so it would pass with either comparison
    /// dropped; the two tests after it move one half each.
    /// RTF is used over PDF because it's a single-shot text write (no PDFKit
    /// rendering pipeline), so the test isn't sensitive to PDF authoring
    /// quirks.
    func testExtractText_rtf_replacedFile_missesCacheAndReturnsFresh() throws {
        let rtfURL = tempDir.appendingPathComponent("changing.rtf")
        let originalContent = #"{\rtf1\ansi Original RTF body content}"#
        try originalContent.write(to: rtfURL, atomically: true, encoding: .utf8)
        let first = DocumentTextExtractor.extract(from: rtfURL)?.extractedText
        XCTAssertNotNil(first)
        XCTAssertTrue(first!.contains("Original RTF body content"),
                      "First read must extract original content; got: \(first ?? "nil")")

        // The replacement is longer, so the SIZE alone forces the miss; the mtime is moved too,
        // two seconds past the first file's, so the state is that of a later edit. Setting it
        // replaces a `Thread.sleep(1.1)` past the one-second timestamp boundary of HFS+ / some
        // APFS configurations — the same state, with no wait (the sleep was the whole of this
        // test's 1.1 s).
        let firstMtime = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: rtfURL.path)[.modificationDate] as? Date)
        let replacementContent = #"{\rtf1\ansi Replaced RTF body — must invalidate cache}"#
        try replacementContent.write(to: rtfURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: firstMtime.addingTimeInterval(2)], ofItemAtPath: rtfURL.path)

        let afterReplace = DocumentTextExtractor.extract(from: rtfURL)?.extractedText
        XCTAssertNotNil(afterReplace)
        XCTAssertTrue(
            afterReplace!.contains("Replaced RTF body"),
            "Cache must miss after file replacement and return fresh content; got: \(afterReplace ?? "nil")"
        )
        XCTAssertFalse(
            afterReplace!.contains("Original RTF body content"),
            "Stale-cache regression: the replaced read still contains pre-replacement text. Got: \(afterReplace!)"
        )
    }

    /// The MTIME half of the cache key on its own: a rewrite to the same number of bytes must
    /// still miss once the mtime moved. Both mtimes are SET, to whole seconds, so the only
    /// thing that tells the two files apart is the half under test.
    ///
    /// RED: drop `cached.mtime == stat.mtime` from the cache hit → the stale extraction comes back.
    func testExtractText_rtf_sameSizeRewrite_missesCacheOnTheMtime() throws {
        let rtfURL = tempDir.appendingPathComponent("same-size.rtf")
        let firstMtime = Date(timeIntervalSince1970: 1_700_000_000)
        try #"{\rtf1\ansi Original RTF body content}"#.write(to: rtfURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: firstMtime], ofItemAtPath: rtfURL.path)
        let firstSize = try XCTUnwrap(fm.attributesOfItem(atPath: rtfURL.path)[.size] as? NSNumber)
        XCTAssertEqual(DocumentTextExtractor.extract(from: rtfURL)?.extractedText?.contains("Original"), true)

        try #"{\rtf1\ansi Replaced RTF body content}"#.write(to: rtfURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: firstMtime.addingTimeInterval(2)], ofItemAtPath: rtfURL.path)
        let attributes = try fm.attributesOfItem(atPath: rtfURL.path)
        XCTAssertEqual(attributes[.size] as? NSNumber, firstSize, "precondition: the size did not move")
        XCTAssertEqual(attributes[.modificationDate] as? Date, firstMtime.addingTimeInterval(2),
                       "precondition: the mtime moved")

        let afterRewrite = DocumentTextExtractor.extract(from: rtfURL)?.extractedText
        XCTAssertEqual(afterRewrite?.contains("Replaced"), true,
                       "a moved mtime must miss the cache even at the same size; got: \(afterRewrite ?? "nil")")
    }

    /// The SIZE half of the cache key on its own: a rewrite that lands on the same mtime — a fast
    /// second write on a one-second-timestamp volume — must still miss once the size changed.
    ///
    /// RED: drop `cached.size == stat.size` from the cache hit → the stale extraction comes back.
    func testExtractText_rtf_sameMtimeRewrite_missesCacheOnTheSize() throws {
        let rtfURL = tempDir.appendingPathComponent("same-mtime.rtf")
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)
        try #"{\rtf1\ansi Original RTF body content}"#.write(to: rtfURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: mtime], ofItemAtPath: rtfURL.path)
        let firstSize = try XCTUnwrap(fm.attributesOfItem(atPath: rtfURL.path)[.size] as? NSNumber)
        XCTAssertEqual(DocumentTextExtractor.extract(from: rtfURL)?.extractedText?.contains("Original"), true)

        try #"{\rtf1\ansi Replaced RTF body content, and a longer one}"#
            .write(to: rtfURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: mtime], ofItemAtPath: rtfURL.path)
        let attributes = try fm.attributesOfItem(atPath: rtfURL.path)
        XCTAssertNotEqual(attributes[.size] as? NSNumber, firstSize, "precondition: the size moved")
        XCTAssertEqual(attributes[.modificationDate] as? Date, mtime, "precondition: the mtime did not move")

        let afterRewrite = DocumentTextExtractor.extract(from: rtfURL)?.extractedText
        XCTAssertEqual(afterRewrite?.contains("Replaced"), true,
                       "a changed size must miss the cache even at the same mtime; got: \(afterRewrite ?? "nil")")
    }

    // MARK: - RTF Extraction

    func testExtractText_rtf_extractsText() {
        let rtfURL = tempDir.appendingPathComponent("test.rtf")
        let rtfContent = #"{\rtf1\ansi Hello from RTF document}"#
        try! rtfContent.write(to: rtfURL, atomically: true, encoding: .utf8)

        let result = DocumentTextExtractor.extract(from: rtfURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("Hello from RTF document"))
    }

    // MARK: - HTML / XML / source-code: raw UTF-8 read, not extraction

    func testExtractText_html_returnsNil_soCallerReadsRawSource() {
        // HTML is source code for a coding tool — callers must read it verbatim
        // (tags visible) via the standard UTF-8 path, not the stripped-text
        // NSAttributedString rendering that used to run here.
        let htmlURL = tempDir.appendingPathComponent("index.html")
        let html = "<html><body><p>Hello from HTML</p></body></html>"
        try! html.write(to: htmlURL, atomically: true, encoding: .utf8)

        let result = DocumentTextExtractor.extract(from: htmlURL)?.extractedText
        XCTAssertNil(result,
                     "extractText must return nil for .html so the caller's raw UTF-8 path handles it; got: \(String(describing: result))")
    }

    func testExtractText_htm_returnsNil() {
        let url = tempDir.appendingPathComponent("legacy.htm")
        try! "<p>hi</p>".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertNil(DocumentTextExtractor.extract(from: url)?.extractedText)
    }

    // MARK: - RTFD Extraction

    func testExtractRTFD_readsInternalTXTRTF() throws {
        let rtfdURL = tempDir.appendingPathComponent("note.rtfd", isDirectory: true)
        try fm.createDirectory(at: rtfdURL, withIntermediateDirectories: true)
        let rtfContent = #"{\rtf1\ansi Hello from RTFD package}"#
        try rtfContent.write(
            to: rtfdURL.appendingPathComponent("TXT.rtf"),
            atomically: true, encoding: .utf8
        )

        let result = DocumentTextExtractor.extract(from: rtfdURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("Hello from RTFD package"),
                      "RTFD extraction should read TXT.rtf inside: got \(result ?? "nil")")
    }

    func testExtractRTFD_missingTXTRTF_returnsFailure() throws {
        let rtfdURL = tempDir.appendingPathComponent("broken.rtfd", isDirectory: true)
        try fm.createDirectory(at: rtfdURL, withIntermediateDirectories: true)
        // No TXT.rtf inside the package.

        let outcome = DocumentTextExtractor.extract(from: rtfdURL)
        guard case .failure = outcome else {
            return XCTFail("RTFD without TXT.rtf must classify as .failure: got \(String(describing: outcome))")
        }
        XCTAssertEqual(outcome?.reason, "RTFD package missing TXT.rtf")
    }

    // MARK: - XLSX Extraction

    func testExtractText_xlsx_extractsMarkdownTable() {
        let xlsxURL = createTestXLSX(
            sharedStrings: ["Name", "Age", "Alice", "30"],
            sheetRows: [
                [("s", "0"), ("s", "1")],       // Name | Age
                [("s", "2"), ("s", "3")],        // Alice | 30
            ]
        )

        let result = DocumentTextExtractor.extract(from: xlsxURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("Name"), "Should contain header")
        XCTAssertTrue(result!.contains("Age"), "Should contain header")
        XCTAssertTrue(result!.contains("Alice"), "Should contain data")
        XCTAssertTrue(result!.contains("30"), "Should contain data")
        XCTAssertTrue(result!.contains("|"), "Should be markdown table format")
        XCTAssertTrue(result!.contains("---"), "Should have markdown separator")
    }

    func testExtractText_xlsx_handlesRichTextSharedStrings() {
        // Rich-text: <si><r><t>bold</t></r><r><t> normal</t></r></si> = one shared string "bold normal"
        let ssXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="2" uniqueCount="2">
          <si><r><rPr><b/></rPr><t>Hello</t></r><r><t> World</t></r></si>
          <si><t>Simple</t></si>
        </sst>
        """

        let sheetXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>
          </sheetData>
        </worksheet>
        """

        let xlsxURL = createMinimalXLSX(
            sharedStringsXML: ssXML,
            sheetXML: sheetXML
        )

        let result = DocumentTextExtractor.extract(from: xlsxURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("Hello World"), "Rich-text should be concatenated: got \(result!)")
        XCTAssertTrue(result!.contains("Simple"))
    }

    // MARK: - DOCX Extraction

    func testExtractDOCX_returnsPlainTextFromSimpleDocument() throws {
        let docXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            <w:p><w:r><w:t>Hello World</w:t></w:r></w:p>
          </w:body>
        </w:document>
        """
        let docxURL = try createDOCX(documentXML: docXML)

        let result = DocumentTextExtractor.extract(from: docxURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("Hello World"),
                      "DOCX extraction should preserve <w:t> content: got \(result!)")
    }

    func testExtractDOCX_preservesMultipleParagraphs() throws {
        let docXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            <w:p><w:r><w:t>First paragraph</w:t></w:r></w:p>
            <w:p><w:r><w:t>Second paragraph</w:t></w:r></w:p>
          </w:body>
        </w:document>
        """
        let docxURL = try createDOCX(documentXML: docXML)

        let result = DocumentTextExtractor.extract(from: docxURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("First paragraph"))
        XCTAssertTrue(result!.contains("Second paragraph"))
        // Paragraph boundaries → newline
        XCTAssertTrue(result!.contains("\n"),
                      "Expected paragraph boundary newline in output: \(result!)")
    }

    func testExtractDOCX_ignoresNonTextElements() throws {
        let docXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            <w:p><w:r><w:t>Before image</w:t></w:r></w:p>
            <w:p><w:r><w:drawing><w:docPr name="Image1" descr="A picture"/></w:drawing></w:r></w:p>
            <w:p><w:r><w:t>After image</w:t></w:r></w:p>
          </w:body>
        </w:document>
        """
        let docxURL = try createDOCX(documentXML: docXML)

        let result = DocumentTextExtractor.extract(from: docxURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("Before image"))
        XCTAssertTrue(result!.contains("After image"))
        XCTAssertFalse(result!.contains("Image1"),
                       "Drawing element name must not leak into text: \(result!)")
        XCTAssertFalse(result!.contains("A picture"),
                       "Drawing description must not leak into text: \(result!)")
    }

    // MARK: - ODT Extraction

    func testExtractODT_returnsPlainTextFromSimpleDocument() throws {
        let contentXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <office:document-content
            xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
            xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">
          <office:body>
            <office:text>
              <text:p>Hello ODT</text:p>
            </office:text>
          </office:body>
        </office:document-content>
        """
        let odtURL = try createODT(contentXML: contentXML)

        let result = DocumentTextExtractor.extract(from: odtURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("Hello ODT"),
                      "ODT extraction should preserve <text:p> content: got \(result!)")
    }

    func testExtractODT_preservesHeadingsAndParagraphs() throws {
        let contentXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <office:document-content
            xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
            xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">
          <office:body>
            <office:text>
              <text:h text:outline-level="1">Chapter One</text:h>
              <text:p>This is the body of chapter one.</text:p>
              <text:p>Second paragraph with a <text:span>highlighted span</text:span> inside.</text:p>
            </office:text>
          </office:body>
        </office:document-content>
        """
        let odtURL = try createODT(contentXML: contentXML)

        let result = DocumentTextExtractor.extract(from: odtURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("Chapter One"), "heading should be in output: \(result!)")
        XCTAssertTrue(result!.contains("This is the body of chapter one."))
        XCTAssertTrue(result!.contains("highlighted span"),
                      "inline span text must join surrounding paragraph text")
    }

    func testExtractODT_suppressesAnnotationMetadata() throws {
        // ODT annotations wrap their own `<text:p>` inside `<office:annotation>`.
        // Without suppression, the annotation body AND metadata (creator, date)
        // would leak into the extracted body text.
        let contentXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <office:document-content
            xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
            xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"
            xmlns:dc="http://purl.org/dc/elements/1.1/">
          <office:body><office:text>
            <text:p>Main body sentence.
              <office:annotation>
                <dc:creator>Reviewer-Only</dc:creator>
                <dc:date>2024-01-01T22:00:00</dc:date>
                <text:p>ANNOTATION-SECRET text that must not leak</text:p>
              </office:annotation>
              Continuation of main body.
            </text:p>
          </office:text></office:body>
        </office:document-content>
        """
        let odtURL = try createODT(contentXML: contentXML)

        let result = DocumentTextExtractor.extract(from: odtURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("Main body sentence"))
        XCTAssertTrue(result!.contains("Continuation of main body"))
        XCTAssertFalse(result!.contains("ANNOTATION-SECRET"),
                       "annotation body must be suppressed: \(result!)")
        XCTAssertFalse(result!.contains("Reviewer-Only"),
                       "annotation creator must not leak into body: \(result!)")
        XCTAssertFalse(result!.contains("2024-01-01"),
                       "annotation date must not leak into body: \(result!)")
    }

    func testExtractDOCX_softLineBreak_emitsNewline() throws {
        // <w:br/> is a soft line break (Shift+Enter in Word). Should become a
        // newline in extracted text, not a silent concatenation.
        let docXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            <w:p><w:r><w:t>before-break</w:t><w:br/><w:t>after-break</w:t></w:r></w:p>
          </w:body>
        </w:document>
        """
        let docxURL = try createDOCX(documentXML: docXML)

        let result = DocumentTextExtractor.extract(from: docxURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("before-break"))
        XCTAssertTrue(result!.contains("after-break"))
        XCTAssertFalse(result!.contains("before-breakafter-break"),
                       "<w:br/> must separate runs with a newline, not concatenate: \(result!)")
    }

    func testExtractDOCX_malformedXML_truncatedMidContent_warnsWithPartialText() throws {
        // Parser reaches <w:t> contents then hits EOF mid-element. Collector
        // must flush the pending runBuffer AND append the warning.
        let docxURL = tempDir.appendingPathComponent("broken-midcontent.docx")
        let truncatedXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body><w:p><w:r><w:t>valid start
        """
        try ZIPArchiveWriter.write(to: docxURL, entries: [
            .init(name: "word/document.xml", data: Data(truncatedXML.utf8), method: .deflate)
        ])

        let outcome = DocumentTextExtractor.extract(from: docxURL)
        XCTAssertEqual(outcome?.extractedText?.contains("valid start"), true,
                       "runBuffer must flush on parse abort so mid-run text is salvaged: \(String(describing: outcome))")
        // The abort rides `warnings` ALONGSIDE the text rather than being glued into it —
        // salvaged content and a caveat about it are two facts, not one string.
        XCTAssertEqual(outcome?.warnings.contains { $0.contains("XML parse stopped early") }, true,
                       "parse abort must be reported as a warning: \(String(describing: outcome))")
    }

    func testExtractDOCX_malformedXML_truncatedBeforeContent_surfacesWarningNotBlankMessage() throws {
        // Parser aborts before reaching any <w:t>. Before the fix, the collector
        // returned "" → caller emitted the misleading "DOCX contains no text".
        // The warning must reach the caller even when text.isEmpty.
        let docxURL = tempDir.appendingPathComponent("broken-preamble.docx")
        let truncatedXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <w:document xmlns:w="http://schemas.open
        """
        try ZIPArchiveWriter.write(to: docxURL, entries: [
            .init(name: "word/document.xml", data: Data(truncatedXML.utf8), method: .deflate)
        ])

        let outcome = DocumentTextExtractor.extract(from: docxURL)
        // A parse that aborted before any content is a FAILURE, not a blank document — and
        // it must not be returned as TEXT either, which is what handing back the bare
        // warning marker used to do.
        guard case .failure = outcome else {
            return XCTFail("pre-content abort must classify as .failure: \(String(describing: outcome))")
        }
        XCTAssertEqual(outcome?.reason?.contains("XML parse stopped early"), true,
                       "the failure must name the parse abort: \(String(describing: outcome))")
        XCTAssertNotEqual(outcome?.reason, "DOCX contains no text",
                          "must not mask parse failure as 'blank document'")
    }

    func testExtractODT_malformedXML_truncatedBeforeContent_surfacesWarningNotBlankMessage() throws {
        // ODT analogue of the above — guards the same silent-fail in ODTTextCollector.
        let odtURL = tempDir.appendingPathComponent("broken-preamble.odt")
        let truncatedXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0
        """
        try ZIPArchiveWriter.write(to: odtURL, entries: [
            .init(name: "content.xml", data: Data(truncatedXML.utf8), method: .deflate)
        ])

        let outcome = DocumentTextExtractor.extract(from: odtURL)
        guard case .failure = outcome else {
            return XCTFail("pre-content abort must classify as .failure: \(String(describing: outcome))")
        }
        XCTAssertEqual(outcome?.reason?.contains("XML parse stopped early"), true,
                       "the failure must name the parse abort: \(String(describing: outcome))")
        XCTAssertNotEqual(outcome?.reason, "ODT contains no text",
                          "must not mask parse failure as 'blank document'")
    }

    // MARK: - XLSX partial-failure error propagation

    func testExtractXLSX_sharedStringsCRCInvalid_warnsButContinues() throws {
        // Corrupt the sharedStrings entry's CRC so `ZIPReader.readEntry` throws
        // `.crcMismatch` — the extractor must catch it, flag sharedStringsFailed,
        // and still surface numeric sheet content while reporting the caveat.
        //
        // The caveat rides `warnings` rather than being prepended to the text: a reader
        // that scans bytes (the search scanner) cannot tell a prepended notice from the
        // spreadsheet's own words, and would have matched a query against it.
        let sharedXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><si><t>hello</t></si></sst>
        """
        let sheetXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1"><c r="A1"><v>99</v></c></row>
          </sheetData>
        </worksheet>
        """
        let xlsxURL = tempDir.appendingPathComponent("bad-shared-strings.xlsx")
        try ZIPArchiveWriter.write(to: xlsxURL, entries: [
            .init(name: "xl/sharedStrings.xml",
                  data: Data(sharedXML.utf8),
                  method: .deflate,
                  overrideCRC: 0xDEADBEEF),
            .init(name: "xl/worksheets/sheet1.xml",
                  data: Data(sheetXML.utf8),
                  method: .deflate),
        ])

        let outcome = DocumentTextExtractor.extract(from: xlsxURL)
        XCTAssertEqual(
            outcome?.warnings.contains { $0.contains("shared string table unreadable") }, true,
            "sharedStrings CRC error must surface the named warning: \(String(describing: outcome))"
        )
        XCTAssertEqual(outcome?.extractedText?.contains("99"), true,
                       "numeric cells must still be extracted: \(String(describing: outcome))")
        XCTAssertEqual(outcome?.extractedText?.contains("shared string table unreadable"), false,
                       "the caveat must not be inlined into the searchable text")
    }

    func testExtractXLSX_sharedStringsFailure_butSheetSurvives_warnsInOutput() throws {
        // Build an XLSX where sharedStrings.xml is missing (not just empty).
        // Worksheets still parse numeric cells correctly but string cells
        // show as integer indices — we must warn the reader.
        let sheetXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1"><c r="A1"><v>42</v></c><c r="B1" t="s"><v>0</v></c></row>
          </sheetData>
        </worksheet>
        """
        let xlsxURL = tempDir.appendingPathComponent("no-shared-strings.xlsx")
        try ZIPArchiveWriter.write(to: xlsxURL, entries: [
            // Note: no xl/sharedStrings.xml entry — the lookup returns nil (not
            // a throw). This path is the "survives gracefully" case.
            .init(name: "xl/worksheets/sheet1.xml", data: Data(sheetXML.utf8), method: .deflate),
        ])

        let result = DocumentTextExtractor.extract(from: xlsxURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("42"), "numeric cell should still render: \(result!)")
        // sharedStrings entry missing is treated as empty (valid case);
        // warning is only for when reading THROWS. This is an absence-path test
        // — it should NOT warn.
        XCTAssertFalse(result!.contains("unreadable"),
                       "missing-but-not-corrupt sharedStrings should not produce warning: \(result!)")
    }

    // MARK: - PPTX Extraction

    func testExtractText_pptx_extractsSlideText() {
        let pptxURL = createTestPPTX(slides: [
            "Welcome to the presentation",
            "Second slide content here",
        ])

        let result = DocumentTextExtractor.extract(from: pptxURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("Slide 1"))
        XCTAssertTrue(result!.contains("Welcome to the presentation"))
        XCTAssertTrue(result!.contains("Slide 2"))
        XCTAssertTrue(result!.contains("Second slide content here"))
    }

    // MARK: - Export

    func testExport_pdf_producesData() {
        let data = DocumentTextExtractor.export(text: "Test PDF export", to: .pdf)
        XCTAssertNotNil(data)
        XCTAssertTrue(data!.count > 0)
    }

    func testExport_rtf_producesValidRTF() {
        let data = DocumentTextExtractor.export(text: "Test RTF export", to: .rtf)
        XCTAssertNotNil(data)
        let text = String(data: data!, encoding: .utf8)
        XCTAssertNotNil(text)
        XCTAssertTrue(text!.contains("rtf"), "Should be RTF format")
    }

    func testExport_docx_producesValidDOCX() {
        let data = DocumentTextExtractor.export(text: "Test DOCX export", to: .docx)
        XCTAssertNotNil(data)
        // DOCX is a ZIP file, starts with PK signature
        XCTAssertTrue(data!.count > 4)
        XCTAssertEqual(data![0], 0x50) // 'P'
        XCTAssertEqual(data![1], 0x4B) // 'K'
    }

    func testExport_pdf_roundtrip() {
        let original = "Roundtrip PDF test content"
        guard let pdfData = DocumentTextExtractor.export(text: original, to: .pdf) else {
            XCTFail("PDF export returned nil"); return
        }

        let pdfURL = tempDir.appendingPathComponent("roundtrip.pdf")
        try! pdfData.write(to: pdfURL)

        let extracted = DocumentTextExtractor.extract(from: pdfURL)?.extractedText
        XCTAssertNotNil(extracted)
        XCTAssertTrue(extracted!.contains("Roundtrip PDF test content"))
    }

    func testExport_rtf_roundtrip() {
        let original = "Roundtrip RTF test content"
        guard let rtfData = DocumentTextExtractor.export(text: original, to: .rtf) else {
            XCTFail("RTF export returned nil"); return
        }

        let rtfURL = tempDir.appendingPathComponent("roundtrip.rtf")
        try! rtfData.write(to: rtfURL)

        let extracted = DocumentTextExtractor.extract(from: rtfURL)?.extractedText
        XCTAssertNotNil(extracted)
        XCTAssertTrue(extracted!.contains("Roundtrip RTF test content"))
    }

    // MARK: - CreateArtifactTool format threading

    func testCreateArtifactTool_passesFormatInSignal() async {
        let tool = CreateArtifactTool.makeInstance(dependencies: ToolHandlerDependencies(
            workFolderRoot: tempDir,
            resolver: SandboxPathResolver(workFolderRoot: tempDir, internalDir: tempDir),
            fileManager: .default,
            internalDir: tempDir,
            searchExploratoryByDefault: false,
            readFileMaxLines: 0,
            searchMaxResults: AppDefaults.searchMaxResults,
            searchContextBefore: AppDefaults.searchContextBefore,
            searchContextAfter: AppDefaults.searchContextAfter
        ))
        let context = ToolExecutionContext(workFolderRoot: tempDir, taskID: 0, runID: 0, roleID: "r")
        let args: [String: Any] = ["name": "Report", "content": "# Report", "format": "pdf"]
        let result = await tool.handle(context: context, args: args)

        XCTAssertFalse(result.isError)
        if case .artifact(let name, let content, let format) = result.signal {
            XCTAssertEqual(name, "Report")
            XCTAssertEqual(content, "# Report")
            XCTAssertEqual(format, "pdf")
        } else {
            XCTFail("Expected .artifact signal, got \(String(describing: result.signal))")
        }
    }

    func testCreateArtifactTool_nilFormatWhenOmitted() async {
        let tool = CreateArtifactTool.makeInstance(dependencies: ToolHandlerDependencies(
            workFolderRoot: tempDir,
            resolver: SandboxPathResolver(workFolderRoot: tempDir, internalDir: tempDir),
            fileManager: .default,
            internalDir: tempDir,
            searchExploratoryByDefault: false,
            readFileMaxLines: 0,
            searchMaxResults: AppDefaults.searchMaxResults,
            searchContextBefore: AppDefaults.searchContextBefore,
            searchContextAfter: AppDefaults.searchContextAfter
        ))
        let context = ToolExecutionContext(workFolderRoot: tempDir, taskID: 0, runID: 0, roleID: "r")
        let args: [String: Any] = ["name": "Report", "content": "# Report"]
        let result = await tool.handle(context: context, args: args)

        if case .artifact(_, _, let format) = result.signal {
            XCTAssertNil(format)
        } else {
            XCTFail("Expected .artifact signal")
        }
    }

    // MARK: - DocumentConstants

    func testDocumentConstants_supportedReadExtensions_containsAllExpected() {
        let expected: Set<String> = ["pdf", "docx", "doc", "rtf", "rtfd", "odt", "xlsx", "pptx"]
        XCTAssertEqual(DocumentConstants.supportedReadExtensions, expected)
    }

    func testDocumentConstants_mimeTypes_coversAllReadExtensions() {
        // Every read extension except .rtfd (package, no single MIME)
        // must have a MIME type.
        for ext in DocumentConstants.supportedReadExtensions where ext != "rtfd" {
            XCTAssertNotNil(
                DocumentConstants.mimeTypes[ext],
                "Missing MIME type for extension: \(ext)"
            )
        }
    }

    // MARK: - Helpers: Create Test Fixtures

    /// Minimal DOCX: only `word/document.xml` is required for our extractor;
    /// `[Content_Types].xml` is included for realism but not consulted.
    private func createDOCX(documentXML: String) throws -> URL {
        let url = tempDir.appendingPathComponent("test.docx")
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="xml" ContentType="application/xml"/>
        </Types>
        """
        try ZIPArchiveWriter.write(to: url, entries: [
            .init(name: "[Content_Types].xml", data: Data(contentTypes.utf8), method: .deflate),
            .init(name: "word/document.xml", data: Data(documentXML.utf8), method: .deflate),
        ])
        return url
    }

    /// Minimal ODT: only `content.xml` is consulted by our extractor;
    /// `mimetype` entry is included for realism.
    private func createODT(contentXML: String) throws -> URL {
        let url = tempDir.appendingPathComponent("test.odt")
        let mimetype = "application/vnd.oasis.opendocument.text"
        try ZIPArchiveWriter.write(to: url, entries: [
            // ODT spec requires `mimetype` first and stored (not compressed), but
            // our extractor doesn't care — we just need content.xml readable.
            .init(name: "mimetype", data: Data(mimetype.utf8), method: .stored),
            .init(name: "content.xml", data: Data(contentXML.utf8), method: .deflate),
        ])
        return url
    }

    private func createTestPDF(text: String) -> URL {
        let url = tempDir.appendingPathComponent("test.pdf")
        let pdfDoc = PDFDocument()
        let page = createPDFPageWithText(text)
        pdfDoc.insert(page, at: 0)
        pdfDoc.write(to: url)
        return url
    }

    private func createPDFPageWithText(_ text: String) -> PDFPage {
        let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792)
        let data = NSMutableData()
        var mediaBox = pageRect

        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!

        context.beginPDFPage(nil)
        let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
        ]
        let attributedString = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attributedString)
        context.textPosition = CGPoint(x: 72, y: 700)
        CTLineDraw(line, context)
        context.endPDFPage()
        context.closePDF()

        let pdfDoc = PDFDocument(data: data as Data)!
        return pdfDoc.page(at: 0)!
    }

    /// Create a minimal XLSX from pre-built XML strings.
    private func createMinimalXLSX(sharedStringsXML: String, sheetXML: String) -> URL {
        let xlsxURL = tempDir.appendingPathComponent("test.xlsx")
        try! ZIPArchiveWriter.write(to: xlsxURL, entries: [
            .init(name: "xl/sharedStrings.xml", data: Data(sharedStringsXML.utf8), method: .deflate),
            .init(name: "xl/worksheets/sheet1.xml", data: Data(sheetXML.utf8), method: .deflate),
        ])
        return xlsxURL
    }

    /// Create a test XLSX with shared strings and cell data.
    private func createTestXLSX(
        sharedStrings: [String],
        sheetRows: [[(type: String, value: String)]]
    ) -> URL {
        var ssEntries = ""
        for s in sharedStrings {
            ssEntries += "<si><t>\(s)</t></si>"
        }
        let ssXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" \
        count="\(sharedStrings.count)" uniqueCount="\(sharedStrings.count)">
        \(ssEntries)
        </sst>
        """

        var rowsXML = ""
        for (ri, row) in sheetRows.enumerated() {
            var cellsXML = ""
            for (ci, cell) in row.enumerated() {
                let colLetter = String(UnicodeScalar(65 + ci)!)
                let ref = "\(colLetter)\(ri + 1)"
                cellsXML += "<c r=\"\(ref)\" t=\"\(cell.type)\"><v>\(cell.value)</v></c>"
            }
            rowsXML += "<row r=\"\(ri + 1)\">\(cellsXML)</row>"
        }

        let sheetXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>\(rowsXML)</sheetData>
        </worksheet>
        """

        return createMinimalXLSX(sharedStringsXML: ssXML, sheetXML: sheetXML)
    }

    /// Create a test PPTX with slide text.
    private func createTestPPTX(slides: [String]) -> URL {
        let pptxURL = tempDir.appendingPathComponent("test.pptx")
        let entries: [ZIPArchiveWriter.EntrySpec] = slides.enumerated().map { i, text in
            let slideXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
                    xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
              <p:cSld><p:spTree><p:sp><p:txBody>
                <a:p><a:r><a:t>\(text)</a:t></a:r></a:p>
              </p:txBody></p:sp></p:spTree></p:cSld>
            </p:sld>
            """
            return .init(
                name: "ppt/slides/slide\(i + 1).xml",
                data: Data(slideXML.utf8),
                method: .deflate
            )
        }
        try! ZIPArchiveWriter.write(to: pptxURL, entries: entries)
        return pptxURL
    }

    // MARK: - Truncation + RTF type verification (A1, A2)

    func testExtractText_truncationAtByteCap_emitsMarkerAndRespectsUTF8Cap() throws {
        // Reads an RTF file whose decoded UTF-8 length exceeds maxExtractionBytes.
        // Result must carry the truncation marker AND honour the byte budget
        // (allowing only the fixed marker suffix on top). RTF is the cheapest
        // extractable format to build programmatically — ASCII body inside a
        // minimal `{\rtf1\ansi ...}` wrapper round-trips through NSAttributedString.
        let oversize = String(repeating: "a", count: DocumentConstants.maxExtractionBytes + 1024)
        let rtfURL = tempDir.appendingPathComponent("big.rtf")
        let rtf = #"{\rtf1\ansi\deff0 "# + oversize + "}"
        try rtf.write(to: rtfURL, atomically: true, encoding: .utf8)

        let result = DocumentTextExtractor.extract(from: rtfURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.hasSuffix("bytes)"),
                      "result must carry the truncation marker: …\(result!.suffix(40))")
        XCTAssertTrue(result!.contains("... (truncated at \(DocumentConstants.maxExtractionBytes) bytes)"),
                      "marker text must name the actual cap: \(result!.suffix(60))")
        let marker = "\n\n... (truncated at \(DocumentConstants.maxExtractionBytes) bytes)"
        XCTAssertLessThanOrEqual(
            result!.utf8.count,
            DocumentConstants.maxExtractionBytes + marker.utf8.count,
            "result bytes must not exceed maxExtractionBytes + marker length"
        )
    }

    func testTruncateToUTF8Bytes_multiByteGrapheme_neverExceedsCap() {
        // "a\u{0301}" (combining acute) is 3 UTF-8 bytes. Cut at 2 bytes → must
        // snap back to 0 and return an empty string, not a torn grapheme.
        let s = "a\u{0301}"
        let out = DocumentTextExtractor.truncateToUTF8Bytes(s, maxBytes: 2)
        XCTAssertLessThanOrEqual(out.utf8.count, 2)
        // Emoji clusters: "👨‍👩‍👧" is 18 bytes via ZWJ sequence — cutting at 10
        // must still snap to a Character boundary and not exceed 10 bytes.
        let emoji = "👨‍👩‍👧"
        let outEmoji = DocumentTextExtractor.truncateToUTF8Bytes(emoji, maxBytes: 10)
        XCTAssertLessThanOrEqual(outEmoji.utf8.count, 10)
    }

    func testExtractRTF_nonRTFFileWithRTFExtension_returnsFailure() throws {
        // HTML content saved under .rtf extension. Either NSAttributedString
        // throws (catch branch → "could not read RTF") or parses and the
        // documentAttributes type check rejects with "not valid RTF".
        // Either way the caller sees a failure message, NOT bogus content.
        let rtfURL = tempDir.appendingPathComponent("mislabeled.rtf")
        try "<html><body><p>not actually RTF</p></body></html>"
            .write(to: rtfURL, atomically: true, encoding: .utf8)

        let outcome = DocumentTextExtractor.extract(from: rtfURL)
        guard case .failure = outcome else {
            return XCTFail("non-RTF content in a .rtf file must classify as .failure: \(String(describing: outcome))")
        }
        XCTAssertNil(outcome?.extractedText,
                     "non-RTF content must not be returned as decoded text")
    }

    // MARK: - XLSX inline-string multi-run (B1)

    func testExtractXLSX_inlineStringSingleRun_stillWorks() throws {
        // Regression guard for the two-buffer fix: a simple single-run inline
        // string must still render correctly. Without the `inInlineT` guard,
        // the two-buffer rewrite could have lost the single-run case.
        let sheetXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1">
              <c r="A1" t="inlineStr"><is><t>solo</t></is></c>
            </row>
          </sheetData>
        </worksheet>
        """
        let xlsxURL = tempDir.appendingPathComponent("inline-single-run.xlsx")
        try ZIPArchiveWriter.write(to: xlsxURL, entries: [
            .init(name: "xl/worksheets/sheet1.xml", data: Data(sheetXML.utf8), method: .deflate),
        ])

        let result = DocumentTextExtractor.extract(from: xlsxURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("solo"),
                      "single-run inline string must still render: \(result!)")
    }

    func testExtractXLSX_sheetCRCCorrupt_surfacesInErrorsButOtherSheetsRender() throws {
        // Exercises the per-sheet error-surfacing path behind the B2 fix:
        // one sheet with a bad CRC throws inside `extractXLSX`, error is
        // captured, remaining sheets still appear in the output. Before B2's
        // tightening, a missing-body path could return silently; now any
        // failure mode on a per-sheet basis lands in the `errors` list.
        let goodSheet = """
        <?xml version="1.0" encoding="UTF-8"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData><row r="1"><c r="A1"><v>GOOD</v></c></row></sheetData>
        </worksheet>
        """
        let badSheet = """
        <?xml version="1.0" encoding="UTF-8"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData><row r="1"><c r="A1"><v>WILL_NOT_APPEAR</v></c></row></sheetData>
        </worksheet>
        """
        let xlsxURL = tempDir.appendingPathComponent("mixed-sheets.xlsx")
        try ZIPArchiveWriter.write(to: xlsxURL, entries: [
            .init(name: "xl/worksheets/sheet1.xml",
                  data: Data(goodSheet.utf8),
                  method: .deflate),
            .init(name: "xl/worksheets/sheet2.xml",
                  data: Data(badSheet.utf8),
                  method: .deflate,
                  overrideCRC: 0xBAADF00D),
        ])

        let result = DocumentTextExtractor.extract(from: xlsxURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("GOOD"),
                      "surviving sheet must render: \(result!)")
        XCTAssertFalse(result!.contains("WILL_NOT_APPEAR"),
                       "failed sheet must not leak content: \(result!)")
    }

    func testExtractXLSX_sharedStringsRichText_richTextRunsConcatenate() throws {
        // Shared-strings side of the two-buffer pattern — mirrors B1 on the
        // sheet-level inline-string case but protects the sharedStrings parser
        // which already had the pattern. Guards against accidental regression.
        let sharedXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <si><r><t>part-</t></r><r><t>one</t></r></si>
        </sst>
        """
        let sheetXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData><row r="1"><c r="A1" t="s"><v>0</v></c></row></sheetData>
        </worksheet>
        """
        let xlsxURL = tempDir.appendingPathComponent("shared-richtext.xlsx")
        try ZIPArchiveWriter.write(to: xlsxURL, entries: [
            .init(name: "xl/sharedStrings.xml", data: Data(sharedXML.utf8), method: .deflate),
            .init(name: "xl/worksheets/sheet1.xml", data: Data(sheetXML.utf8), method: .deflate),
        ])

        let result = DocumentTextExtractor.extract(from: xlsxURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("part-one"),
                      "sharedStrings rich-text runs must concatenate: \(result!)")
    }

    func testExtractRTF_validRTF_stillDecodes() throws {
        // Regression guard for A2: the documentType-verification must not
        // reject legitimate RTF content.
        let rtfURL = tempDir.appendingPathComponent("valid.rtf")
        try #"{\rtf1\ansi\deff0 Legitimate RTF content}"#
            .write(to: rtfURL, atomically: true, encoding: .utf8)

        let result = DocumentTextExtractor.extract(from: rtfURL)?.extractedText
        XCTAssertEqual(result?.contains("Legitimate RTF content"), true,
                       "valid RTF must decode and must not be rejected by the type check: \(String(describing: result))")
    }

    func testExtractXLSX_inlineStringMultipleRuns_concatenatesAllT() throws {
        // Inline-string cell with rich-text runs: <is><r><t>hel</t></r><r><t>lo</t></r></is>.
        // Before the two-buffer fix, only the last <t> survived → cell read as "lo".
        let sheetXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1">
              <c r="A1" t="inlineStr"><is><r><t>hel</t></r><r><t>lo</t></r></is></c>
            </row>
          </sheetData>
        </worksheet>
        """
        let xlsxURL = tempDir.appendingPathComponent("inline-multi-run.xlsx")
        try ZIPArchiveWriter.write(to: xlsxURL, entries: [
            .init(name: "xl/worksheets/sheet1.xml", data: Data(sheetXML.utf8), method: .deflate),
        ])

        let result = DocumentTextExtractor.extract(from: xlsxURL)?.extractedText
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("hello"),
                      "multi-run inline string must concatenate all <t> runs: \(result!)")
    }
}
