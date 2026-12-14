// LOCAL acceptance check for v2.2's OCR fixes (not committed data).
//
// The fixes were driven by one real 22-page document whose words are
// drawn as images. It is third-party, so it is never committed; instead,
// point the harness at your own copy:
//
//   DISTILL_ACCEPTANCE_PDF=/path/to/document.pdf swift run convtest samples
//
// Add DISTILL_ACCEPTANCE_OUT=/path/out.md to keep the converted Markdown
// for inspection; nothing is saved otherwise.
//
// and it evaluates the fix document's checklist against the conversion,
// printing PASS, FAIL or KNOWN-LIMITATION per item. Only FAIL fails the
// run. KNOWN-LIMITATION marks what Vision cannot deliver at the shipped
// settings (see each item); if it ever does, the item prints PASS.
//
// The probes are short phrases from the checklist itself, never exact
// OCR text: Vision's output varies a little between runs (measured).

import Foundation

enum AcceptanceChecklist {

    enum Status: String {
        case pass = "PASS"
        case fail = "FAIL"
        case knownLimitation = "KNOWN-LIMITATION"
    }

    struct Item {
        let name: String
        let status: Status
        let detail: String
    }

    static func evaluate(markdown: String, pageCount: Int) -> [Item] {
        let lines = markdown.components(separatedBy: "\n")
        let tables = MarkdownTable.all(in: markdown)
        return [
            options(markdown),
            questions(lines),
            articles(lines, markdown),
            question13(lines),
            numberedTables(tables),
            table4Placement(lines),
            symbolsAndCodes(markdown),
            plusMinus(markdown),
            furniture(lines, markdown, pageCount: pageCount),
            acronyms(lines),
        ]
    }

    // MARK: - Items

    /// Eligibility "Option 1" through "Option 6".
    private static func options(_ markdown: String) -> Item {
        let missing = (1...6).filter { !matches(markdown, "\\bOption\\s+\($0)\\b") }
        return Item(name: "Options 1-6 present",
                    status: missing.isEmpty ? .pass : .fail,
                    detail: missing.isEmpty ? "all 6" : "missing \(missing)")
    }

    /// A line that starts with question `number`, in any of the forms the
    /// output or the reference uses: "13- Do…", "13-Do…", "13. Do…",
    /// "> 13. Do…", "- 13) Do…". The text must start with a capital, so a
    /// clause number like "2-16 Private…" is not question 2.
    private static func questionLine(_ number: Int, in lines: [String]) -> String? {
        lines.first { matches($0, "^(?:[>*\\-]+\\s*)*\(number)\\s*[-.)]\\s*[A-Z]") }
    }

    /// Stakeholder questions 1-40, each with its number.
    private static func questions(_ lines: [String]) -> Item {
        let missing = (1...40).filter { questionLine($0, in: lines) == nil }
        return Item(name: "Questions 1-40 each with its number",
                    status: missing.isEmpty ? .pass : .fail,
                    detail: missing.isEmpty ? "all 40" : "missing \(missing)")
    }

    /// Articles 6-3 to 6-6 (the page 2.1.1 turned into placeholders) and
    /// the diagram title on the same page.
    private static func articles(_ lines: [String], _ markdown: String) -> Item {
        let missing = (3...6).map { "6-\($0)" }.filter { article in
            !lines.contains { matches($0, "^(?:[#>*\\-]+\\s*)*\(article)(?:\\*\\*)?\\s+[A-Z]") }
        }
        let hasTitle = markdown.contains("Light-License Types")
        return Item(name: "Articles 6-3..6-6 and 'Light-License Types'",
                    status: missing.isEmpty && hasTitle ? .pass : .fail,
                    detail: "missing articles \(missing), diagram title \(hasTitle ? "present" : "missing")")
    }

    /// Question 13 crosses the diagonal watermark; 2.1.1 garbled it. The
    /// probe is the question's first 10 words.
    private static func question13(_ lines: [String]) -> Item {
        let expected = "Do you agree that private networks in the 4100-4200 MHz"
        guard let line = questionLine(13, in: lines) else {
            return Item(name: "Q13 starts correctly", status: .fail, detail: "question 13 not found")
        }
        let text = line.replacingOccurrences(of: "^(?:[>*\\-]+\\s*)*13\\s*[-.)]\\s*", with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return Item(name: "Q13 starts correctly",
                    status: text.hasPrefix(expected) ? .pass : .fail,
                    detail: String(text.prefix(expected.count + 10)))
    }

    /// Tables 1-7 as Markdown tables, recognised by their header cells.
    /// (Tables 2 and 4 have identical headers and rows, so the first such
    /// table counts as Table 2 and the second as Table 4. Captions don't
    /// identify a table reliably: Vision's text order around them varies
    /// between runs, measured on this document.)
    private static func numberedTables(_ tables: [MarkdownTable]) -> Item {
        func header(_ table: MarkdownTable) -> String { table.header.joined(separator: " ").lowercased() }
        let emissionMasks = tables.filter { header($0).contains("frequency offset") && header($0).contains("eirp density") }
        let coordination = tables.first { header($0).contains("coordination radius") }
        let hasTable7Row = coordination?.rows.contains { row in
            row.count >= 2 && textSimilarity(row[0], "Medium-Power to Medium-Power") >= 0.9 && row[1].contains("55 km")
        } ?? false
        let found: [Int: Bool] = [
            1: tables.contains { header($0).contains("bandwidth") && header($0).contains("eirp limit") },
            2: emissionMasks.count >= 1,
            3: tables.contains { header($0).contains("trp density") },
            4: emissionMasks.count >= 2,
            5: tables.contains { header($0).contains("frequency zone") },
            6: tables.contains { header($0).contains("distance from runway") },
            7: hasTable7Row,
        ]
        let present = found.filter(\.value).keys.sorted()
        let missing = found.filter { !$0.value }.keys.sorted()
        // Measured in v2.2's experiments: Vision's table model never
        // proposes Table 3, and proposes Table 6 only at a render setting
        // that loses another table (the render choice kept the setting
        // with more tables overall). Their cells stay plain lines, as in
        // 2.1.1.
        let visionMisses: Set<Int> = [3, 6]
        let status: Status = missing.isEmpty ? .pass
            : Set(missing).isSubset(of: visionMisses) ? .knownLimitation : .fail
        return Item(name: "Tables 1-7 as Markdown tables (with the Table 7 '55 km' row)",
                    status: status,
                    detail: "\(present.count)/7 tables: \(present.map { "T\($0)" }.joined(separator: " "))"
                        + (missing.isEmpty ? "" : "; plain lines: \(missing.map { "T\($0)" }.joined(separator: " "))"
                           + (status == .knownLimitation ? " (Vision proposes no table there)" : ""))
                        + "; " + (hasTable7Row ? "Table 7 row 'Medium-Power to Medium-Power | 55 km' present"
                                               : "Table 7 row missing"))
    }

    /// Table 4 belongs to clause 8-6-3, before section 8-7. Vision's
    /// document request listed its cells after the 8-7 text, which once
    /// put it under 8-7 with its caption stranded above (fixed by
    /// OCRTableSegmenter.placement; the lines now come from
    /// RecognizeTextRequest, which lists them in page order there).
    /// It is the second emission-mask table (see numberedTables).
    private static func table4Placement(_ lines: [String]) -> Item {
        let name = "Table 4 placed under 8-6-3, before section 8-7"
        let headers = lines.indices.filter { index in
            let line = lines[index].lowercased()
            return line.hasPrefix("|") && line.contains("frequency offset") && line.contains("eirp density")
                && lines.indices.contains(index + 1) && lines[index + 1].hasPrefix("|---")
        }
        guard headers.count >= 2,
              let section = lines.firstIndex(where: { matches($0, "^(?:#+\\s*)?8-7\\s+Out-of-Band") }) else {
            return Item(name: name, status: .fail, detail: "Table 4 or the 8-7 heading not found")
        }
        return Item(name: name, status: headers[1] < section ? .pass : .fail,
                    detail: "Table 4 at line \(headers[1] + 1), 8-7 heading at line \(section + 1)")
    }

    private static func symbolsAndCodes(_ markdown: String) -> Item {
        let missing = ["3GPP", "PNC1"].filter { !markdown.contains($0) }
        return Item(name: "'3GPP' and 'PNC1' present", status: missing.isEmpty ? .pass : .fail,
                    detail: missing.isEmpty ? "both" : "missing \(missing)")
    }

    /// "±" is not in Vision's recognition alphabet (measured: it reads
    /// "+", "#", "÷" or "t"), and repairing it with a regex would corrupt
    /// real "+" and "#" text elsewhere, so this can only pass if a future
    /// Vision learns the symbol.
    private static func plusMinus(_ markdown: String) -> Item {
        let found = markdown.contains("±5 to ±10 MHz")
        let readAs = markdown.components(separatedBy: "\n")
            .first { $0.contains("5 to ") && $0.contains("10 MHz") }
            .map { String($0.prefix(60)) } ?? "no '5 to … 10 MHz' line"
        return Item(name: "'±5 to ±10 MHz' present", status: found ? .pass : .knownLimitation,
                    detail: found ? "present" : "Vision has no '±'; read as: \(readAs)")
    }

    /// No page reduced to picture placeholders (U+FFFC), and no line that
    /// is only a page number. Without page boundaries in the output, a
    /// "page number" is a number-only line whose value could be a page
    /// (1...page count), bare or in the forms 2.1.1 printed: "(12)",
    /// "15)". A leak repeats on every page (2.1.1 printed several on this
    /// document); one such line alone is a table cell or a figure label,
    /// so it takes two to fail.
    private static func furniture(_ lines: [String], _ markdown: String, pageCount: Int) -> Item {
        let placeholders = markdown.unicodeScalars.filter { $0 == "\u{FFFC}" }.count
        let pageNumberLike = lines.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard matches(trimmed, "^\\(?\\d{1,3}\\)?$"),
                  let value = Int(trimmed.filter(\.isNumber)) else { return false }
            return (1...max(1, pageCount)).contains(value)
        }
        return Item(name: "No U+FFFC placeholders, no page-number lines",
                    status: placeholders == 0 && pageNumberLike.count < 2 ? .pass : .fail,
                    detail: "U+FFFC \(placeholders), number-only lines in page range \(pageNumberLike)")
    }

    /// The acronym list keeps each acronym with its meaning.
    private static func acronyms(_ lines: [String]) -> Item {
        let paired = lines.contains { matches($0, "\\bMCC\\b.*Mobile Country Code") }
        return Item(name: "MCC paired with 'Mobile Country Code'", status: paired ? .pass : .fail,
                    detail: paired ? "same line / table row" : "not on one line")
    }
}
