import Foundation

/// Extracts plain text from a DOCX (Office Open XML) package.
///
/// Reads `word/document.xml` and concatenates text from `<w:t>` elements, with
/// paragraph boundaries (`<w:p>`) becoming newlines. Pure Swift via `ZIPReader`
/// + `XMLParser`.
nonisolated enum ZIPXMLDocumentExtractor {
    static func extract(
        from url: URL,
        entryName: String,
        emptyReason: String,
        unreadScope: String,
        collect: (Data) -> (text: String, parseError: String?)
    ) -> DocumentExtractionOutcome {
        let data: Data?
        do {
            data = try ZIPReader.readEntry(named: entryName, from: url)
        } catch {
            return .failure(reason: ToolErrorHandler.classify(error).message)
        }
        guard let xmlData = data else {
            return .failure(reason: "\(entryName) missing")
        }
        let collected = collect(xmlData)
        if collected.text.isEmpty {
            // A parse that aborted before any content is a FAILURE, not a blank document —
            // the two were indistinguishable while both returned "".
            if let parseError = collected.parseError {
                return .failure(reason: parseError)
            }
            // Only the main XML part was opened, so "no text" is a fact about what we
            // read, not about the document — unread parts can hold text we never saw.
            return .empty(reason: emptyReason, scope: .mainPartOnly(unread: unreadScope))
        }
        return .text(collected.text, warnings: collected.parseError.map { [$0] } ?? [])
    }
}

nonisolated protocol ZIPXMLDocumentFormat: DocumentFormatExtractor {
    static var entryName: String { get }
    static var emptyReason: String { get }
    static var unreadScope: String { get }
    static func collect(data: Data) -> (text: String, parseError: String?)
}

nonisolated extension ZIPXMLDocumentFormat {
    func extract(from url: URL) -> DocumentExtractionOutcome {
        ZIPXMLDocumentExtractor.extract(
            from: url,
            entryName: Self.entryName,
            emptyReason: Self.emptyReason,
            unreadScope: Self.unreadScope,
            collect: Self.collect(data:)
        )
    }
}

nonisolated struct DOCXDocumentExtractor: ZIPXMLDocumentFormat {
    static let entryName = "word/document.xml"
    static let emptyReason = "DOCX contains no text"
    static let unreadScope = "headers, footers, footnotes and comments"

    static func collect(data: Data) -> (text: String, parseError: String?) {
        DOCXTextCollector.collect(data: data)
    }
}

/// Parses DOCX `word/document.xml` into plain text.
/// Joins `<w:t>` contents; `<w:p>` boundaries emit `"\n"`. `<w:br/>` emits
/// a newline inside a paragraph. Ignores drawings and everything outside `<w:t>`.
nonisolated private final class DOCXTextCollector: NSObject, XMLParserDelegate {
    private var accumulator = ""
    private var inText = false
    private var runBuffer = ""

    /// Returns extracted plain text alongside the parse abort, if any, as separate
    /// values. They are reported separately because they coexist: an abort partway
    /// through leaves real text AND a caveat about it, and a caller told only "here is
    /// a string" cannot tell a truncation notice from the document's own words.
    static func collect(data: Data) -> (text: String, parseError: String?) {
        let collector = DOCXTextCollector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        let parsed = parser.parse()
        if !parsed { collector.accumulator += collector.runBuffer }
        let text = collector.accumulator.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !parsed else { return (text, nil) }
        // The line number is the one fact the model can act on; `parserError`'s
        // `localizedDescription` is Foundation's localized prose (playbook R1.8.2).
        return (text, "XML parse stopped early at line \(parser.lineNumber); content may be truncated")
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String,
        namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]
    ) {
        if elementName == "w:t" {
            inText = true
            runBuffer = ""
        }
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String,
        namespaceURI: String?, qualifiedName: String?
    ) {
        switch elementName {
        case "w:t":
            accumulator += runBuffer
            inText = false
        case "w:p":
            accumulator += "\n"
        case "w:br":
            // Soft line break inside a paragraph (Shift+Enter in Word).
            accumulator += runBuffer
            runBuffer = ""
            accumulator += "\n"
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText { runBuffer += string }
    }
}
