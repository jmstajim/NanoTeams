import Foundation

/// Extracts text from a PPTX (PresentationML) package, joining each slide's
/// `<a:t>` runs into a labelled section. Slides are ordered by their numeric
/// suffix (`slide12.xml` → 12) rather than lexically.
nonisolated struct PPTXDocumentExtractor: DocumentFormatExtractor {
    func extract(from url: URL) -> DocumentExtractionOutcome {
        let entryNames: [String]
        do {
            entryNames = try ZIPReader.listEntries(at: url).map(\.name)
        } catch {
            return .failure(reason: ToolErrorHandler.classify(error).message)
        }
        let slideEntries = entryNames
            .filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }
            .sorted { Self.slideNumber($0) < Self.slideNumber($1) }

        guard !slideEntries.isEmpty else {
            return .failure(reason: "no slide content found")
        }

        var sections: [String] = []
        var capturedError: String?
        for (index, entry) in slideEntries.prefix(DocumentConstants.maxPPTXSlides).enumerated() {
            appendSlideSection(
                entry: entry, slideNumber: index + 1, from: url,
                into: &sections, capturedError: &capturedError)
        }
        return finishExtraction(sections: sections, capturedError: capturedError)
    }

    private func appendSlideSection(
        entry: String, slideNumber: Int, from url: URL,
        into sections: inout [String], capturedError: inout String?
    ) {
        let slideData: Data?
        do {
            slideData = try ZIPReader.readEntry(named: entry, from: url)
        } catch {
            capturedError = ToolErrorHandler.classify(error).message
            return
        }
        guard let slideData else { return }
        let texts = XMLTextCollector.collect(data: slideData, tagName: "a:t")
        let joined = texts
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: " ")
        if !joined.isEmpty {
            sections.append("**Slide \(slideNumber):** \(joined)")
        }
    }

    private func finishExtraction(
        sections: [String], capturedError: String?
    ) -> DocumentExtractionOutcome {
        if sections.isEmpty {
            if let capturedError { return .failure(reason: capturedError) }
            return .empty(reason: "no text content in slides",
                          scope: .mainPartOnly(unread: "speaker notes, slide masters and layouts"))
        }
        return .text(sections.joined(separator: "\n\n"),
                     warnings: capturedError.map { ["slide unreadable: \($0)"] } ?? [])
    }

    /// Extract slide number from path like "ppt/slides/slide12.xml" → 12.
    static func slideNumber(_ path: String) -> Int {
        let name = (path as NSString).lastPathComponent
        let digits = name.filter(\.isNumber)
        return Int(digits) ?? 0
    }
}

/// Collects text content from all occurrences of a specific XML element.
nonisolated private final class XMLTextCollector: NSObject, XMLParserDelegate {
    private let targetTag: String
    private(set) var texts: [String] = []
    private var isInTag = false
    private var buffer = ""

    private init(tagName: String) {
        self.targetTag = tagName
        super.init()
    }

    static func collect(data: Data, tagName: String) -> [String] {
        let collector = XMLTextCollector(tagName: tagName)
        let parser = XMLParser(data: data)
        parser.delegate = collector
        parser.parse()
        return collector.texts
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String,
        namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]
    ) {
        if elementName == targetTag {
            isInTag = true
            buffer = ""
        }
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String,
        namespaceURI: String?, qualifiedName: String?
    ) {
        if elementName == targetTag {
            texts.append(buffer)
            isInTag = false
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if isInTag { buffer += string }
    }
}
