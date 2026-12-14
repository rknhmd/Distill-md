//
//  OCRTables.swift
//  DistillCore
//
//  Tables on OCR'd PDF pages. Vision's RecognizeDocumentsRequest (macOS
//  26+) detects tables itself; this file turns one of them into a grid
//  of cell lines, writes a grid as a GitHub Markdown table, and splices
//  accepted tables into the page's line stream.
//
//  Distill never infers table structure from line positions itself.
//  Measured on 150 pages of real text PDFs forced through OCR at 180 dpi,
//  a geometry heuristic emitted 15 false or garbled tables (slides with
//  two text boxes, two-column papers, numbered clauses, signature
//  blocks), where Vision's tables filtered by OCRTableGuards emitted none
//  (at the shipped 216 dpi: one, code beside its printed output). We only
//  veto Vision's tables (OCRTableGuards) and re-read doubtful cells
//  (OCRTableRefiner).
//

import Foundation
import CoreGraphics
import Vision

/// A table as Vision reported it: rows x columns x the lines in each cell.
nonisolated struct OCRTableGrid: Sendable, Equatable {
    /// cells[row][column] holds that cell's lines; an empty array is an
    /// empty cell. Every row has the same number of columns.
    var cells: [[[OCRLine]]]
    /// The table's outline: normalized, bottom-left origin, like OCRLine.box.
    var box: CGRect

    var rowCount: Int { cells.count }
    var columnCount: Int { cells.first?.count ?? 0 }

    // MARK: Cell text

    /// One cell's text on a single line, since a Markdown cell can't hold
    /// a line break. Fragments on the same visual line are read left to
    /// right, then lines top to bottom, joined with spaces. A word broken
    /// across lines ("verifia-" + "bility") is rejoined, but only for a
    /// letter, a hyphen, then a lowercase continuation, so "4100-" +
    /// "4200" and "Medium-" + "Power" keep their hyphens.
    func text(row: Int, column: Int) -> String {
        var joined = ""
        for line in cells[row][column].sorted(by: Self.readsBefore) {
            let piece = line.text.trimmingCharacters(in: .whitespaces)
            guard !piece.isEmpty else { continue }
            if joined.hasSuffix("-"), joined.dropLast().last?.isLetter == true, piece.first?.isLowercase == true {
                joined.removeLast()
                joined += piece
            } else {
                joined += joined.isEmpty ? piece : " " + piece
            }
        }
        return joined
    }

    /// Every cell's text, row by row.
    var rowTexts: [[String]] {
        (0..<rowCount).map { row in (0..<columnCount).map { text(row: row, column: $0) } }
    }

    /// Reading order inside a cell. Two fragments whose heights overlap
    /// by more than half the smaller one are on the same visual line, so
    /// the left one comes first; otherwise the higher one does (with a
    /// bottom-left origin, higher means a larger maxY).
    private static func readsBefore(_ a: OCRLine, _ b: OCRLine) -> Bool {
        if OCRTableGuards.areOnSameVisualLine(a.box, b.box) { return a.box.minX < b.box.minX }
        return a.box.maxY > b.box.maxY
    }

    // MARK: Markdown

    /// The table in GitHub Markdown. The first row is the header (Markdown
    /// requires one; a table without a header row in the source gets its
    /// first data row as the header, which is still a valid table). A "|"
    /// inside a cell is escaped so it can't split the cell.
    var markdown: String {
        let rows = rowTexts.map { cells in
            "| " + cells.map(Self.escapingPipes).joined(separator: " | ") + " |"
        }
        let separator = "|" + String(repeating: "---|", count: columnCount)
        return ([rows[0], separator] + rows.dropFirst()).joined(separator: "\n")
    }

    /// A cell's text with each "|" escaped as "\|". GitHub reads "\\" as
    /// one escaped backslash, so a backslash already in front of a pipe
    /// would cancel the escape: "C:\|D" escaped naively is "C:\\|D",
    /// which splits the cell. So the backslashes in front of a pipe are
    /// doubled first ("C:\\\|D"). Other backslashes are left alone, so
    /// the raw text stays readable.
    static func escapingPipes(_ text: String) -> String {
        var result = ""
        var backslashes = 0                              // waiting in front of the next character
        for character in text {
            if character == "\\" {
                backslashes += 1
                continue
            }
            let pending = String(repeating: "\\", count: character == "|" ? backslashes * 2 : backslashes)
            result += pending + (character == "|" ? "\\|" : String(character))
            backslashes = 0
        }
        return result + String(repeating: "\\", count: backslashes)
    }

    // MARK: Lines the table covers

    /// Slack around the table's outline when deciding which page lines
    /// lie inside it: 0.002 of the page (about 1.5 pt on a Letter page),
    /// far less than a line's height, so it only absorbs rounding at the
    /// outline. Value from the tables experiment, where it was validated
    /// on every test set.
    static let lineCaptureMargin: CGFloat = 0.002

    /// Whether `line` belongs to this table: its centre lies inside the
    /// (slightly padded) outline. Used both by the lost-text guard and by
    /// the segmenter, so the words checked are exactly the words replaced.
    func covers(_ line: OCRLine) -> Bool {
        box.insetBy(dx: -Self.lineCaptureMargin, dy: -Self.lineCaptureMargin)
            .contains(CGPoint(x: line.box.midX, y: line.box.midY))
    }
}

extension OCRTableGrid {
    /// The grid of one Vision table. A cell spanning several rows or
    /// columns puts its text in its first (top-left) slot and leaves the
    /// others empty. Nil for a table with no cells.
    init?(_ table: DocumentObservation.Container.Table) {
        let allCells = table.rows.flatMap { $0 }
        guard let lastRow = allCells.map(\.rowRange.upperBound).max(),
              let lastColumn = allCells.map(\.columnRange.upperBound).max(),
              allCells.allSatisfy({ $0.rowRange.lowerBound >= 0 && $0.columnRange.lowerBound >= 0 })
        else { return nil }

        var cells = Array(repeating: Array(repeating: [OCRLine](), count: lastColumn + 1), count: lastRow + 1)
        var filled = Set<[Int]>()
        for cell in allCells {
            let slot = [cell.rowRange.lowerBound, cell.columnRange.lowerBound]
            // A spanning cell could be listed under every row it spans;
            // place it once.
            guard filled.insert(slot).inserted else { continue }
            cells[slot[0]][slot[1]] = cell.content.text.lines.compactMap(OCRLine.init)
        }
        self.init(cells: cells, box: table.boundingRegion.boundingBox.cgRect)
    }
}

// MARK: - Splicing tables into the line stream

nonisolated enum OCRTableSegmenter {

    /// Cuts the page's lines into blocks. The lines an accepted table
    /// covers are replaced by one `.table` block; every other line passes
    /// through unchanged and in order, grouped into `.lines` blocks
    /// between tables. A table that covers no line is not emitted; there
    /// is nothing for it to replace.
    ///
    /// Where a table goes: where the first of its lines was in Vision's
    /// order, moved earlier past any lines just before it that lie BELOW
    /// the table (see `placement`). Vision's order is otherwise kept
    /// as-is: re-sorting by position breaks multi-column pages.
    static func segment(_ lines: [OCRLine], tables: [OCRTableGrid]) -> [OCRBlock] {
        // Which table, if any, owns each line.
        let owners: [Int?] = lines.map { line in tables.firstIndex { $0.covers(line) } }

        // Each emitted table and the line index it goes before, in order.
        let placements = tables.indices
            .compactMap { table in
                placement(of: table, tables: tables, lines: lines, owners: owners).map { (table: table, before: $0) }
            }
            .sorted { $0.before < $1.before }

        var blocks: [OCRBlock] = []
        var pending: [OCRLine] = []
        var next = 0                                     // next placement to emit
        for index in lines.indices {
            while next < placements.count, placements[next].before == index {
                if !pending.isEmpty {
                    blocks.append(.lines(pending))
                    pending = []
                }
                let table = placements[next].table
                let covered = zip(lines, owners).filter { $0.1 == table }.map(\.0)
                blocks.append(.table(markdown: tables[table].markdown, box: tables[table].box, lines: covered))
                next += 1
            }
            // A table's own lines are inside its block.
            if owners[index] == nil { pending.append(lines[index]) }
        }
        if !pending.isEmpty { blocks.append(.lines(pending)) }
        return blocks
    }

    /// The index of the line a table's block goes before, or nil if the
    /// table covers no line.
    ///
    /// Vision can list the text below a table before the table's own
    /// cells. Measured on the failing document's page 13 when the page's
    /// lines came from RecognizeDocumentsRequest: section 8-6-3, then
    /// Table 4's caption, the 8-7 heading and clause 8-7-1, and only then
    /// Table 4's cells, so the table landed under section 8-7 with its
    /// caption stranded above it. (RecognizeTextRequest, which reads the
    /// lines now, lists them in page order there.) So the table moves back
    /// past every line right before it that sits below it: centre under
    /// the table's bottom edge, overlapping its columns. It stops at the
    /// first line that doesn't (text above the table, text in another
    /// column, another table's cells), so it only ever moves earlier, and
    /// only past text it really precedes on the page.
    static func placement(of table: Int, tables: [OCRTableGrid], lines: [OCRLine], owners: [Int?]) -> Int? {
        guard var place = owners.firstIndex(of: table) else { return nil }
        while place > 0, owners[place - 1] == nil, tables[table].liesAbove(lines[place - 1]) {
            place -= 1
        }
        return place
    }
}

extension OCRTableSegmenter {
    /// `lines` with the ones `grid` covers put in row order: top row
    /// first, and left to right within a row. They take the places those
    /// lines had in the list, so every other line keeps its position.
    ///
    /// Used for a form the guards rejected (OCRTableGuards' formLabels):
    /// RecognizeTextRequest reads a two-column form down its label column
    /// and then down its value column (measured on ocrtables.pdf: all 8
    /// labels, then all 8 values), which parts every value from its
    /// label. In row order each label is followed by its value.
    static func orderedByRows(_ lines: [OCRLine], of grid: OCRTableGrid) -> [OCRLine] {
        // The centre of each row (vertical) and each column (horizontal),
        // from the lines Vision put in the grid's cells; nil for a row or
        // column with no text.
        func centre(of cells: [[OCRLine]], _ axis: (CGRect) -> CGFloat) -> CGFloat? {
            let boxes = cells.flatMap { $0 }.map(\.box)
            return boxes.isEmpty ? nil : axis(boxes.reduce(CGRect.null) { $0.union($1) })
        }
        let rowCentres = grid.cells.map { centre(of: $0, \.midY) }
        let columnCentres = (0..<grid.columnCount).map { column in
            centre(of: grid.cells.map { $0[column] }, \.midX)
        }
        // The index of the centre nearest `value`.
        func nearest(_ value: CGFloat, in centres: [CGFloat?]) -> Int {
            var best = 0
            var bestDistance = CGFloat.infinity
            for (index, centre) in centres.enumerated() {
                guard let centre, abs(centre - value) < bestDistance else { continue }
                best = index
                bestDistance = abs(centre - value)
            }
            return best
        }

        // The places in `lines` the form covers, and the cell each of
        // those lines sits in.
        let places = lines.indices.filter { grid.covers(lines[$0]) }
        let entries = places.map { index in
            (index: index,
             row: nearest(lines[index].box.midY, in: rowCentres),
             column: nearest(lines[index].box.midX, in: columnCentres))
        }
        // Row first, then column; the original index breaks ties, so the
        // lines of one cell keep Vision's order.
        let sorted = entries.sorted { a, b in
            if a.row != b.row { return a.row < b.row }
            if a.column != b.column { return a.column < b.column }
            return a.index < b.index
        }
        var result = lines
        for (place, entry) in zip(places, sorted) { result[place] = lines[entry.index] }
        return result
    }
}

extension OCRTableGrid {
    /// Whether this table sits above `line`: the line's centre is below
    /// the table's bottom edge (bottom-left origin: a smaller y), and the
    /// line's x-span overlaps the table's.
    func liesAbove(_ line: OCRLine) -> Bool {
        line.box.midY < box.minY && line.box.maxX > box.minX && line.box.minX < box.maxX
    }
}
