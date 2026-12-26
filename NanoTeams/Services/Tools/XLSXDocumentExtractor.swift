import Foundation

/// Extracts text from an XLSX (SpreadsheetML) package, rendering each worksheet
/// as a markdown table. Resolves shared-string references; surfaces a warning
/// (instead of failing) when the shared-string table is unreadable but cells
/// still parse.
nonisolated struct XLSXDocumentExtractor: DocumentFormatExtractor {
    func extract(from url: URL) -> DocumentExtractionOutcome {
        var errors: [String] = []
        let shared = loadSharedStrings(from: url, errors: &errors)
        let sheetEntries: [String]
        do {
            sheetEntries = try listSheetEntries(from: url)
        } catch {
            return .failure(reason: ToolErrorHandler.classify(error).message)
        }
        guard !sheetEntries.isEmpty else {
            let reason = errors.isEmpty ? "no worksheet data found" : errors.joined(separator: "; ")
            return .failure(reason: reason)
        }
        let sections = extractSheetSections(
            entries: sheetEntries, from: url, sharedStrings: shared.strings, errors: &errors)
        return finishExtraction(
            sections: sections, errors: errors, sharedStringsFailed: shared.failed)
    }

    private func loadSharedStrings(
        from url: URL, errors: inout [String]
    ) -> (strings: [String], failed: Bool) {
        do {
            if let data = try ZIPReader.readEntry(named: "xl/sharedStrings.xml", from: url) {
                return (SharedStringsParser.parse(data: data), false)
            }
            return ([], false)
        } catch {
            errors.append("shared strings: \(error)")
            return ([], true)
        }
    }

    private func listSheetEntries(from url: URL) throws -> [String] {
        try ZIPReader.listEntries(at: url)
            .map(\.name)
            .filter { $0.hasPrefix("xl/worksheets/sheet") && $0.hasSuffix(".xml") }
            .sorted()
    }

    private func extractSheetSections(
        entries: [String], from url: URL, sharedStrings: [String], errors: inout [String]
    ) -> [String] {
        var sections: [String] = []
        for (sheetOffset, entry) in entries.enumerated() {
            if let section = extractSingleSheet(
                entry: entry, sheetNumber: sheetOffset + 1, from: url,
                sharedStrings: sharedStrings, errors: &errors) {
                sections.append(section)
            }
        }
        return sections
    }

    private func extractSingleSheet(
        entry: String, sheetNumber: Int, from url: URL,
        sharedStrings: [String], errors: inout [String]
    ) -> String? {
        let data: Data?
        do {
            data = try ZIPReader.readEntry(named: entry, from: url)
        } catch {
            errors.append("sheet \(sheetNumber): \(error)")
            return nil
        }
        guard let sheetData = data else {
            errors.append("sheet \(sheetNumber): listed in archive but entry body missing")
            return nil
        }
        let rows = XLSXSheetParser.parse(data: sheetData, sharedStrings: sharedStrings)
        guard !rows.isEmpty else { return nil }
        return "### Sheet \(sheetNumber)\n\n" + Self.formatMarkdownTable(rows: rows, maxRows: DocumentConstants.maxXLSXRows)
    }

    private func finishExtraction(
        sections: [String], errors: [String], sharedStringsFailed: Bool
    ) -> DocumentExtractionOutcome {
        if sections.isEmpty {
            guard errors.isEmpty else { return .failure(reason: errors.joined(separator: "; ")) }
            return .empty(reason: "empty spreadsheet",
                          scope: .mainPartOnly(unread: "charts, pivot caches and cell comments"))
        }
        var warnings = errors
        if sharedStringsFailed {
            warnings.append("shared string table unreadable — string cells may show as integer indices")
        }
        return .text(sections.joined(separator: "\n\n"), warnings: warnings)
    }

    static func formatMarkdownTable(rows: [[String]], maxRows: Int) -> String {
        let limited = Array(rows.prefix(maxRows))
        let colCount = limited.map(\.count).max() ?? 0
        guard colCount > 0 else { return "" }

        var lines: [String] = []
        for (i, row) in limited.enumerated() {
            let padded = (0..<colCount).map { col in
                col < row.count ? row[col].replacingOccurrences(of: "|", with: "\\|") : ""
            }
            lines.append("| " + padded.joined(separator: " | ") + " |")
            if i == 0 {
                lines.append("|" + String(repeating: " --- |", count: colCount))
            }
        }

        if rows.count > maxRows {
            lines.append("\n... (\(rows.count - maxRows) more rows)")
        }

        return lines.joined(separator: "\n")
    }
}

/// Parses XLSX `sharedStrings.xml` into an array of string values.
/// Handles rich-text entries (`<si><r><t>bold</t></r><r><t> normal</t></r></si>`)
/// by concatenating all `<t>` text within each `<si>` element.
nonisolated private final class SharedStringsParser: NSObject, XMLParserDelegate {
    private(set) var strings: [String] = []
    private var inSI = false
    private var inT = false
    private var currentString = ""
    private var currentT = ""

    static func parse(data: Data) -> [String] {
        let p = SharedStringsParser()
        let parser = XMLParser(data: data)
        parser.delegate = p
        parser.parse()
        return p.strings
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String,
        namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]
    ) {
        if elementName == "si" {
            inSI = true
            currentString = ""
        }
        if elementName == "t" && inSI {
            inT = true
            currentT = ""
        }
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String,
        namespaceURI: String?, qualifiedName: String?
    ) {
        if elementName == "t" && inT {
            currentString += currentT
            inT = false
        }
        if elementName == "si" && inSI {
            strings.append(currentString)
            inSI = false
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inT { currentT += string }
    }
}

/// Parses XLSX worksheet XML into a 2D array of cell display strings.
nonisolated private final class XLSXSheetParser: NSObject, XMLParserDelegate {
    private let sharedStrings: [String]
    private(set) var rows: [[String]] = []
    private var currentRow: [String] = []
    private var cellType = ""
    private var cellValue = ""
    private var inValue = false
    private var inInlineString = false
    private var inlineText = ""
    private var inInlineT = false
    private var currentInlineT = ""

    private init(sharedStrings: [String]) {
        self.sharedStrings = sharedStrings
        super.init()
    }

    static func parse(data: Data, sharedStrings: [String]) -> [[String]] {
        let p = XLSXSheetParser(sharedStrings: sharedStrings)
        let parser = XMLParser(data: data)
        parser.delegate = p
        parser.parse()
        return p.rows
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String,
        namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]
    ) {
        switch elementName {
        case "row":
            currentRow = []
        case "c":
            cellType = attributes["t"] ?? ""
            cellValue = ""
            inlineText = ""
        case "v":
            inValue = true
        case "is":
            inInlineString = true
        case "t" where inInlineString:
            inInlineT = true
            currentInlineT = ""
        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String,
        namespaceURI: String?, qualifiedName: String?
    ) {
        switch elementName {
        case "v":
            inValue = false
        case "is":
            inInlineString = false
        case "t" where inInlineT:
            inlineText += currentInlineT
            inInlineT = false
        case "c":
            appendCompletedCell()
        case "row":
            if !currentRow.isEmpty { rows.append(currentRow) }
        default:
            break
        }
    }

    private func appendCompletedCell() {
        if cellType == "inlineStr" {
            currentRow.append(inlineText)
        } else if cellType == "s", let index = Int(cellValue), sharedStrings.indices.contains(index) {
            currentRow.append(sharedStrings[index])
        } else {
            currentRow.append(cellValue)
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inValue { cellValue += string }
        if inInlineT { currentInlineT += string }
    }
}
