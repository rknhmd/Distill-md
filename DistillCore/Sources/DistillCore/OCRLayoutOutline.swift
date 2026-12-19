//
//  OCRLayoutOutline.swift
//  DistillCore
//
//  The document's clause numbers, read in order before layout: which
//  numbered lines head a section.
//
//  Numbered documents nest their clauses: "4-2" holds "4-2-1", "4-2-2",
//  and so on. A number whose next clause in reading order is its own
//  first sub-clause ("4-2-7", then "4-2-7-1") heads a section, however
//  its title is set. The heading rules (OCRBlockClassifier) need this
//  when a document sets its section titles in bold at body size, which
//  no geometry separates from a clause. Measured on a 66-page
//  consultation: 17 of its 49 numbered headings were plain text. Its six
//  top-level sections are numbered "1-" (the rules wanted "1."), and 11
//  subsection titles failed the gates that keep clauses out of the
//  headings: one starts with a digit ("3-2-4 60 GHz band plan"),
//  seven have more than 10 words (two of them over two lines), and three
//  are wider than 60% of the text column. With the outline, all 49 are
//  headings at the reference's levels, and no other line of that
//  document or of its 22-page annex changes.
//
//  The outline reads clause numbers as OCRLineEnds left them. On that
//  document Vision added a "/" or a second "1" to 7 lone clause numbers
//  ("4-2-7-1/", "4-2-9-11"); OCRLineEnds removes those strokes from
//  the ink, so the outline sees the numbers the page prints.
//

import Foundation

/// A clause number at the start of a line: "4-2-7" is [4, 2, 7].
nonisolated struct OCRClauseNumber: Sendable, Hashable {
    var parts: [Int]
    /// How the number is written: the separator between its parts or,
    /// for a single number, the mark after it ("-" in "2- Terms",
    /// "." in "3. Fees"). Siblings share it, so a question "2." never
    /// counts as the section after "1- Scope".
    var style: Character

    /// The clause number `text` starts with (OCRLayoutPatterns.clauseNumber),
    /// or nil. A single number needs its "-" or ".": a bare "3" is a page
    /// number, a list item or a quantity far more often.
    static func parse(_ text: String) -> OCRClauseNumber? {
        guard let match = OCRLayoutPatterns.clauseNumber.prefixMatch(in: text),
              let numberRange = Range(match.range(at: 1), in: text) else { return nil }
        let number = text[numberRange]
        let trailing = Range(match.range(at: 2), in: text).map { text[$0] }
        guard let style = number.first(where: { $0 == "-" || $0 == "." }) ?? trailing?.first else { return nil }
        let parts = number.split(whereSeparator: { $0 == "-" || $0 == "." }).compactMap { Int($0) }
        return OCRClauseNumber(parts: parts, style: style)
    }

    /// "4-2-7-1" is the first sub-clause of "4-2-7", and "8-1" of "8."
    /// (the style may change a level down).
    func isFirstChild(of parent: OCRClauseNumber) -> Bool {
        parts == parent.parts + [1]
    }

    /// "2-" follows "1-", and "4-2-8" follows "4-2-7".
    func isNextSibling(of previous: OCRClauseNumber) -> Bool {
        guard parts.count == previous.parts.count, style == previous.style,
              let last = parts.last, let previousLast = previous.parts.last else { return false }
        return parts.dropLast() == previous.parts.dropLast() && last == previousLast + 1
    }
}

nonisolated struct OCRDocumentOutline: Sendable {

    /// What the outline says about a clause number.
    enum Standing: Sendable {
        /// Its next clause in reading order is its first sub-clause: it
        /// heads a section. Its title may be long (OCRBlockClassifier).
        case section
        /// Its next clause is its next sibling, and that one is a
        /// `section` ("1- Scope", then "2- Terms", which
        /// "2-1" follows). Only the number's form counts ("1-" needs no
        /// period); the title is held to the usual limits.
        case sibling
    }

    /// Standings by page, then by number: a number can come back
    /// elsewhere in a document (a question "2." after section "2-"), and
    /// the standing belongs to the one the outline saw.
    var standings: [Int: [OCRClauseNumber: Standing]] = [:]

    /// The standing of the number `text` (a line on `page`) starts with,
    /// if any.
    func standing(of text: String, page: Int) -> Standing? {
        OCRClauseNumber.parse(text).flatMap { standings[page]?[$0] }
    }

    // MARK: - Building

    /// The outline of `lines`: every plain line of the document as
    /// (page, text), in reading order (page order, then Vision's order on
    /// the page).
    static func build(_ lines: [(page: Int, text: String)]) -> OCRDocumentOutline {
        var outline = OCRDocumentOutline()
        let clauses: [(page: Int, number: OCRClauseNumber)] = lines.compactMap { line in
            OCRClauseNumber.parse(line.text).map { (line.page, $0) }
        }

        // Sections: the next clause is the first sub-clause. Then the
        // sections' previous siblings.
        var isSection = Array(repeating: false, count: clauses.count)
        for index in clauses.indices.dropLast() where clauses[index + 1].number.isFirstChild(of: clauses[index].number) {
            isSection[index] = true
            outline.standings[clauses[index].page, default: [:]][clauses[index].number] = .section
        }
        for index in clauses.indices.dropLast()
        where !isSection[index] && isSection[index + 1]
            && clauses[index + 1].number.isNextSibling(of: clauses[index].number) {
            outline.standings[clauses[index].page, default: [:]][clauses[index].number] = .sibling
        }
        return outline
    }
}
