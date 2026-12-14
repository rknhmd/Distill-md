// Helpers for checking OCR'd Markdown, whose exact bytes vary from run
// to run (Vision is not deterministic, measured): tables are compared
// cell by cell with a fuzzy match, never byte for byte.

import Foundation

/// A GitHub Markdown table found in converted output.
struct MarkdownTable {
    var header: [String]
    var rows: [[String]]

    /// Every table in `markdown`: a "|---|" separator line, the header
    /// line above it, and the "|" lines below it.
    static func all(in markdown: String) -> [MarkdownTable] {
        let lines = markdown.components(separatedBy: "\n")
        return lines.indices.compactMap { index in
            guard lines[index].hasPrefix("|---"), index > 0, lines[index - 1].hasPrefix("|") else { return nil }
            let body = lines[(index + 1)...].prefix { $0.hasPrefix("|") }
            return MarkdownTable(header: cells(lines[index - 1]), rows: body.map(cells))
        }
    }

    /// "| a | b |" → ["a", "b"]. (Distill escapes a "|" inside a cell as
    /// "\|", which never has spaces on both sides, so this split is safe.)
    static func cells(_ line: String) -> [String] {
        var inner = line.trimmingCharacters(in: .whitespaces)
        if inner.hasPrefix("|") { inner.removeFirst() }
        if inner.hasSuffix("|") { inner.removeLast() }
        return inner.components(separatedBy: " | ").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Header and rows together, as Markdown numbers them (row 0 is the header).
    var allRows: [[String]] { [header] + rows }
}

/// How alike two strings are, from 0 (nothing in common) to 1 (equal
/// after lowercasing and collapsing spaces): 1 minus the edit distance
/// divided by the longer length. One misread letter in a 10-letter cell
/// scores 0.9.
func textSimilarity(_ a: String, _ b: String) -> Double {
    func normalized(_ s: String) -> [Character] {
        Array(s.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " "))
    }
    let x = normalized(a), y = normalized(b)
    if x.isEmpty || y.isEmpty { return x.count == y.count ? 1 : 0 }
    // Levenshtein distance, one row of the table at a time.
    var previous = Array(0...y.count)
    for i in 1...x.count {
        var current = [i] + [Int](repeating: 0, count: y.count)
        for j in 1...y.count {
            let substitution = previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1)
            current[j] = min(previous[j] + 1, current[j - 1] + 1, substitution)
        }
        previous = current
    }
    return 1 - Double(previous[y.count]) / Double(max(x.count, y.count))
}

/// Whether `text` matches the regular expression `pattern` anywhere.
func matches(_ text: String, _ pattern: String) -> Bool {
    text.range(of: pattern, options: .regularExpression) != nil
}
