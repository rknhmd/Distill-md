//
//  OCRTableGuards.swift
//  DistillCore
//
//  Precision guards for the tables Vision detects on OCR'd pages. Vision
//  also calls forms, side-by-side bullet lists, contents pages, code
//  beside its output, and mis-split tables "tables". A wrong table is
//  worse than none, since it scrambles text that would otherwise read
//  fine as lines, so any single guard firing vetoes the table, and its
//  lines are emitted as plain lines, exactly as before tables existed
//  (except a form's, which are put in row order so each label is
//  followed by its value: OCRTableSegmenter.orderedByRows).
//
//  Measured at 180 dpi on 62 candidate tables Vision raised on the test
//  sets (the failing 22-page document, 150 pages of real text PDFs
//  forced through OCR, synthetic negatives, and 240 held-out pages): 22
//  accepted, 40 rejected, and no accepted table was false. The empty-cell
//  and straddle guards did almost all the work; the rest never fired
//  alone and are cheap defence in depth. At the shipped 216 dpi render,
//  one false table got through: code beside its printed output, which
//  Vision now reads with only 1 of 10 cells empty.
//
//  All geometry is in normalized page units (OCRLine.box).
//

import Foundation
import CoreGraphics

nonisolated enum OCRTableGuards {

    /// Why a candidate was vetoed (useful when debugging a document).
    enum Rejection: String, Sendable {
        case tooSmall, emptyCells, straddlesColumns, bulletColumns, formLabels,
             tableOfContents, prose, oversizedCell, lostText
    }

    // MARK: - Thresholds

    /// (a) A table needs at least 2 rows and 2 columns; anything smaller
    /// is just lines.
    static let minimumRows = 2
    static let minimumColumns = 2

    /// (b) Most false tables are mostly air: equation numbers beside
    /// formulas, code beside its output, symbol charts. Measured: accepted
    /// real tables had at most 18% empty cells and rejected false ones at
    /// least 27%; a garbled shortcut card at 21-25% is cut by 20%. This
    /// guard alone decided 23 of the 40 rejections.
    static let maximumEmptyCellFraction = 0.20

    /// (c) Two fragments on one visual line inside one cell, further apart
    /// than this (0.04 of the page width, about 24 pt on Letter), are two
    /// columns' text that Vision merged into one cell. A word space is a
    /// few points, far below that.
    static let mergedColumnGap: CGFloat = 0.04
    /// ...and it takes 2 such cells: one alone could be a single cell
    /// with widely spaced (justified) words, which the failing document's
    /// headers have.
    static let minimumStraddlingCells = 2
    /// (c) A body cell overlapping more than half of another column's
    /// core x-range (and more than 0.01 of the page, so hairline overlaps
    /// of narrow columns don't count) has spilled into that column. The
    /// core is the median left edge to the median right edge of the
    /// column's body cells, needing at least 2 of them. Together with the
    /// merged-gap rule, this decided 4 rejections no other guard caught
    /// (a deck's 3-column table read as 2, merged cells).
    static let maximumCoreOverlapFraction: CGFloat = 0.5
    static let minimumCoreOverlap: CGFloat = 0.01
    static let minimumCellsForColumnCore = 2

    /// (d) A column where at least half of the non-empty body cells start
    /// with a bullet is a list beside a list (a slide), not a table.
    static let minimumBulletedFraction = 0.5
    /// Characters that start a bulleted item. "-", "–" and "*" only
    /// count when followed by a space and a letter, so "-2 dBm" is a value.
    static let bulletCharacters: Set<Character> = ["•", "◦", "▪", "‣", "●", "○", "■", "□", "➢", "✓", "·"]
    /// Two or more of these inside one cell: a whole list in one "cell".
    static let inlineBulletCharacters: Set<Character> = ["•", "●", "▪"]

    /// (e) When at least half of the first column's non-empty cells end in
    /// ":" (and there are at least 2), it's a "Label: value" form.
    /// Measured: Vision raised a synthetic form as a table; this vetoed it.
    static let minimumFormLabelFraction = 0.5

    /// (f) A contents page: at least 3 rows, every row (header included)
    /// ending in a page number that never decreases, or at least 30% of
    /// rows carrying dot leaders. Caught 3 held-out contents pages.
    static let minimumContentsRows = 3
    static let minimumDotLeaderFraction = 0.3

    /// (g) Prose: at least 3 body cells of 4 or more words, more than 40%
    /// of them starting lowercase, means wrapped sentences were cut into
    /// "cells". (Defence in depth; never fired alone.)
    static let minimumWordyCells = 3
    static let wordyCellWords = 4
    static let maximumLowercaseWordyFraction = 0.4

    /// (h) A "cell" with more than 6 lines or 40 words is a text box.
    /// (Defence in depth; never fired alone.)
    static let maximumCellLines = 6
    static let maximumCellWords = 40

    /// (i) The table replaces the page lines inside its outline, so it
    /// must not drop their words: more than 15% of those words missing
    /// from the cells vetoes it. The page lines come from a separate
    /// request (RecognizeTextRequest, see PDFOCR), so this checks the
    /// cells against an independent reading of the same text.
    /// (Defence in depth against data loss; never fired alone in the
    /// guard measurements.)
    static let maximumLostWordFraction = 0.15

    /// Two boxes are on the same visual line when their heights overlap by
    /// more than half the smaller height. Fragments of one line overlap
    /// almost fully; measured in the failing document, a single-line cell
    /// beside a vertically centred two-line cell overlaps each of its
    /// lines by only 14-16%, so 50% keeps those apart.
    static let sameLineOverlap: CGFloat = 0.5

    // MARK: - The check

    /// Nil when the table may be emitted; otherwise the first guard that
    /// vetoed it. `pageLines` are all the lines recognised on the page
    /// (by RecognizeTextRequest, not by the request that found the table).
    static func rejection(for grid: OCRTableGrid, pageLines: [OCRLine]) -> Rejection? {
        guard grid.rowCount >= minimumRows, grid.columnCount >= minimumColumns else { return .tooSmall }
        let rows = grid.rowTexts
        let body = rows.dropFirst()
        let allCells = rows.flatMap { $0 }

        // (b) empty cells
        let emptyFraction = Double(allCells.filter(\.isEmpty).count) / Double(allCells.count)
        if emptyFraction > maximumEmptyCellFraction { return .emptyCells }

        // (c) cells straddling a column boundary
        if straddlesColumns(grid) { return .straddlesColumns }

        // (d) bullet columns
        for column in 0..<grid.columnCount {
            let filled = body.map { $0[column] }.filter { !$0.isEmpty }
            guard !filled.isEmpty else { continue }
            let bulleted = Double(filled.filter(isBulleted).count) / Double(filled.count)
            if bulleted >= minimumBulletedFraction { return .bulletColumns }
        }
        if allCells.contains(where: { $0.filter(inlineBulletCharacters.contains).count >= 2 }) {
            return .bulletColumns
        }

        // (e) form labels
        let firstColumn = rows.map { $0[0] }.filter { !$0.isEmpty }
        if firstColumn.count >= 2 {
            let labelled = Double(firstColumn.filter { $0.hasSuffix(":") }.count) / Double(firstColumn.count)
            if labelled >= minimumFormLabelFraction { return .formLabels }
        }

        // (f) table of contents
        let trailingNumbers = rows
            .compactMap { $0.last(where: { !$0.isEmpty }) }
            .compactMap { Int($0.filter { !$0.isWhitespace }) }
        if rows.count >= minimumContentsRows, trailingNumbers.count == rows.count,
           trailingNumbers == trailingNumbers.sorted() {
            return .tableOfContents
        }
        let leaderRows = rows.filter { $0.contains { $0.contains("....") || $0.contains(". . . .") } }
        if Double(leaderRows.count) / Double(rows.count) >= minimumDotLeaderFraction { return .tableOfContents }

        // (g) prose
        let wordyCells = body.joined().filter { $0.split(separator: " ").count >= wordyCellWords }
        if wordyCells.count >= minimumWordyCells {
            let lowercase = Double(wordyCells.filter { $0.first?.isLowercase == true }.count) / Double(wordyCells.count)
            if lowercase > maximumLowercaseWordyFraction { return .prose }
        }

        // (h) oversized cells
        if grid.cells.contains(where: { $0.contains { $0.count > maximumCellLines } })
            || allCells.contains(where: { $0.split(separator: " ").count > maximumCellWords }) {
            return .oversizedCell
        }

        // (i) lost text
        if lostWordFraction(grid, cellTexts: allCells, pageLines: pageLines) > maximumLostWordFraction {
            return .lostText
        }
        return nil
    }

    // MARK: - Helpers

    static func areOnSameVisualLine(_ a: CGRect, _ b: CGRect) -> Bool {
        let overlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        return overlap > sameLineOverlap * min(a.height, b.height)
    }

    /// "• item" or "- item": a list marker, then (for -, –, *) a space and
    /// a letter.
    static func isBulleted(_ cell: String) -> Bool {
        let characters = Array(cell)
        guard let first = characters.first else { return false }
        if bulletCharacters.contains(first) { return true }
        return "-–*".contains(first) && characters.count >= 3
            && characters[1].isWhitespace && characters[2].isLetter
    }

    /// Guard (c). Body rows only: a header often spans or centres
    /// differently.
    private static func straddlesColumns(_ grid: OCRTableGrid) -> Bool {
        let bodyRows = 1..<grid.rowCount

        // Side-by-side fragments far apart inside one cell.
        var straddling = 0
        for row in bodyRows {
            for column in 0..<grid.columnCount {
                let boxes = grid.cells[row][column].map(\.box)
                let hasGap = boxes.contains { a in
                    boxes.contains { b in areOnSameVisualLine(a, b) && b.minX - a.maxX > mergedColumnGap }
                }
                if hasGap { straddling += 1 }
            }
        }
        if straddling >= minimumStraddlingCells { return true }

        // A cell reaching over most of another column's core.
        func outline(_ row: Int, _ column: Int) -> CGRect? {
            let boxes = grid.cells[row][column].map(\.box)
            return boxes.isEmpty ? nil : boxes.reduce(CGRect.null) { $0.union($1) }
        }
        let cores: [ClosedRange<CGFloat>?] = (0..<grid.columnCount).map { column in
            let outlines = bodyRows.compactMap { outline($0, column) }
            guard outlines.count >= minimumCellsForColumnCore else { return nil }
            let left = median(outlines.map(\.minX)), right = median(outlines.map(\.maxX))
            return left <= right ? left...right : nil
        }
        for row in bodyRows {
            for column in 0..<grid.columnCount {
                guard let cell = outline(row, column) else { continue }
                for (other, core) in cores.enumerated() where other != column {
                    guard let core else { continue }
                    let overlap = min(cell.maxX, core.upperBound) - max(cell.minX, core.lowerBound)
                    let coreWidth = core.upperBound - core.lowerBound
                    if overlap > minimumCoreOverlap, overlap > maximumCoreOverlapFraction * coreWidth { return true }
                }
            }
        }
        return false
    }

    /// Guard (i): the share of word tokens on the page lines the table
    /// covers that are missing from its cells.
    private static func lostWordFraction(_ grid: OCRTableGrid, cellTexts: [String], pageLines: [OCRLine]) -> Double {
        let coveredText = pageLines.filter(grid.covers).map(\.text).joined(separator: " ")
        let total = words(coveredText).count
        guard total > 0 else { return 0 }
        // Count each covered word, then cross off the cells' words; what
        // stays positive is missing from the table.
        var missing = wordCounts(coveredText)
        for (word, count) in wordCounts(cellTexts.joined(separator: " ")) {
            missing[word, default: 0] -= count
        }
        return Double(missing.values.filter { $0 > 0 }.reduce(0, +)) / Double(total)
    }

    /// Lowercased runs of letters and digits.
    private static func words(_ text: String) -> [Substring] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
    }

    private static func wordCounts(_ text: String) -> [String: Int] {
        words(text).reduce(into: [:]) { $0[String($1), default: 0] += 1 }
    }

    /// The upper median (the middle element after sorting). 0 for none.
    static func median(_ values: [CGFloat]) -> CGFloat {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    }
}
