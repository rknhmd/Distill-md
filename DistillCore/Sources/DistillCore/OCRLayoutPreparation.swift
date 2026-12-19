//
//  OCRLayoutPreparation.swift
//  DistillCore
//
//  Step 1 of the OCR layout pass, one page at a time: turn the page's
//  blocks into a stream of lines and tables, drop page furniture, merge
//  lone labels into the text they belong to, and find the page's column
//  regions so each line knows its right margin.
//
//  The stream keeps VISION'S ORDER. Re-sorting lines by position looks
//  tempting, but measured on multi-column pages forced through OCR it
//  wrecked reading order (IEEE paper: order recall 0.906 -> 0.503; A4
//  cheat sheet 0.430 -> 0.195). Vision's own order was never worse.
//

import Foundation
import CoreGraphics

/// One element of the layout stream.
nonisolated enum OCRLayoutItem: Sendable {
    /// A recognised line (or a text-layer line fused in).
    case line(OCRBox)
    /// A finished Markdown table from stage 2, emitted verbatim.
    case table(markdown: String, page: Int)
    /// A figure's caption and the text read inside it (OCRFigureLayout).
    case figure(OCRFigure)
}

/// A page after preparation.
nonisolated struct OCRPreparedPage: Sendable {
    /// Lines and tables in Vision's order, furniture removed, labels merged.
    var items: [OCRLayoutItem]
    /// The page's column regions; each line's `region` indexes this.
    var regions: [OCRRegion]
}

nonisolated enum OCRLayoutPreparation {

    // MARK: - Thresholds

    /// Label absorption. A lone label ("2-1", "•") merges into the text
    /// line to its right when the two share a row: they overlap
    /// vertically by at least half the smaller height, their heights
    /// differ by at most 1.8x, and the gap between them is at most 3
    /// body-line heights (they may also overlap by up to half a line,
    /// since Vision pads its boxes).
    ///
    /// The gap was 2.5 in the layout experiment (renders at 180 and
    /// 300 dpi). At the shipped 216 dpi grey render, measured on the
    /// failing document: 34 of 35 labels sit within 2.5 line heights of
    /// their text, but Vision splits question 40's "40-" off at 2.86,
    /// which broke that question in two. At 3.0 the only other new
    /// merges on the 8-document regression set (forced through OCR) were
    /// two in garbled handwriting; the IEEE paper's two columns, where a
    /// false merge would matter, have no label closer than 3.3.
    static let labelMinimumOverlapFraction: CGFloat = 0.5
    static let labelMaximumHeightRatio: CGFloat = 1.8
    static let labelMaximumGapInBodyLines: CGFloat = 3.0
    static let labelMaximumOverlapInBodyLines: CGFloat = 0.5

    /// Split words. Vision sometimes reports one printed line as two
    /// observations that meet in the middle of a word. Measured on the
    /// 66-page consultation: one line came back as two halves that met
    /// inside a word (as "... harb" and "our ..." would), 0.0 pt apart
    /// on one row; the first half, with its clause number absorbed, then
    /// passed for a numbered heading and cut the paragraph in two. Two
    /// lines consecutive in Vision's order are rejoined, with no space,
    /// when they share a row (as for labels),
    /// are the same text size (within OCRLayout.largeTextHeightRatio),
    /// stand at most 0.1 body-line heights apart (a word space is about
    /// 0.25), and the letters either side of the cut make a word the
    /// document uses elsewhere ("harbour"). Over the consultation, its
    /// 22-page annex, three handwritten lecture documents and the harness
    /// fixtures, one other pair passes the geometry: two handwritten
    /// words written close together, which the word test keeps apart.
    static let splitWordMaximumGapInBodyLines: CGFloat = 0.1

    /// Right margin: the 90th percentile of the right edges of lines with
    /// at least 25 characters (shorter lines mostly end early on
    /// purpose), from at least 3 such lines. With fewer, the region has
    /// no margin, no line counts as "full", and lines get soft breaks
    /// rather than being joined, which is never worse than 2.1.1.
    static let marginMinimumLineLength = 25
    static let marginPercentile = 0.9
    static let marginMinimumLines = 3

    /// Column regions use PDFColumnLayout's rails (8+ lines, a content
    /// band over 100 pt, 3+ lines per column, 70% of lines inside the
    /// columns, column widths within 0.6x, spanning lines only above or
    /// below), with two OCR-specific changes:
    /// - the gutter only needs max(0.4 body-line heights, 3 pt), because
    ///   Vision pads its boxes (a 14 pt gutter measures about 7 pt);
    /// - each column's median line must fill at least half its width
    ///   (the "fill rail"), so a table's columns don't count as text
    ///   columns.
    /// Regions are used for margins only; reading order stays Vision's.
    ///
    /// A spanning line in the header or footer band (the top or bottom
    /// 8% of the page) is a header or footer wherever it sits. Measured
    /// on the IEEE paper forced through OCR: Vision put the running
    /// header's left half in the left column's bin, so the full-width
    /// text-layer copy of the header that fusion adds was no longer
    /// "above the columns" and vetoed them; columns were found on 1 of
    /// 28 pages instead of 27, and the left column's lines lost their
    /// margin and stopped joining.
    static let columnMinimumLines = 8
    static let columnMinimumContentWidth: CGFloat = 100
    static let columnMidlineSlack: CGFloat = 0.02
    static let columnMinimumLinesEach = 3
    static let columnMinimumShare = 0.7
    static let columnMinimumGutterInBodyLines: CGFloat = 0.4
    static let columnMinimumGutterPoints: CGFloat = 3
    static let columnMinimumWidthRatio: CGFloat = 0.6
    static let columnMinimumFill: CGFloat = 0.5
    static let columnSpanningSlack: CGFloat = 2

    // MARK: - Preparation

    static func prepare(_ page: OCRLayoutPage, context: OCRDocumentContext) -> OCRPreparedPage {
        // The page as a stream, tables in place.
        var items: [OCRLayoutItem] = []
        for block in page.blocks {
            switch block {
            case .lines(let lines):
                for line in lines {
                    let box = OCRBox(line, pageNumber: page.number, pageSize: page.size)
                    if !box.text.isEmpty { items.append(.line(box)) }
                }
            case .table(let markdown, _, _):
                items.append(.table(markdown: markdown, page: page.number))
            }
        }

        // The line items, and one slot per line: setting a slot to nil
        // drops that line from the stream.
        let lines: [OCRBox] = items.compactMap { item in
            if case .line(let box) = item { return box }
            return nil
        }
        var slots: [OCRBox?] = lines

        // 1. Furniture: page numbers, running headers, watermarks.
        //    Lines that stay are flagged when they stand alone in the
        //    band (chained isolation, see isolatedMarginLines), so they
        //    never join a paragraph across a page break.
        let tableLines = OCRDocumentContext.tableLines(of: page)
        let isolated = OCRDocumentContext.isolatedMarginLines(
            lines, tableLines: tableLines, pageHeight: page.size.height, bodyHeight: context.bodyHeight)
        let standalone = OCRDocumentContext.isolatedMarginLines(
            lines, tableLines: tableLines, pageHeight: page.size.height, bodyHeight: context.bodyHeight, chained: true)
        var furniture = lines.indices.map {
            context.isFurniture(lines[$0], pageSize: page.size, isIsolatedMarginLine: isolated.contains($0))
        }
        // Safety net: furniture never empties a page. A page whose every
        // line looks like furniture keeps them all. In review, sideways
        // scans (before OCRPageOrientation) lost every line as
        // "watermarks" and the page vanished; whatever the next misjudged
        // layout is, the page keeps its text. The cost: a scan holding
        // only furniture (a blank page with its page number) prints that
        // furniture, as 2.1.1 did.
        //
        // Except a watermark that other pages show at the same place
        // (isWatermarkScrap): that is evidence from the whole document,
        // not this page's layout misjudged. Measured on the 66-page
        // document whose words are images: one blank page holds only its
        // two-word diagonal watermark, which the net put back as two
        // one-word paragraphs.
        if furniture.allSatisfy({ $0 }) { furniture = lines.map { context.isWatermarkScrap($0, pageSize: page.size) } }
        for index in slots.indices {
            if furniture[index] {
                slots[index] = nil
            } else if standalone.contains(index) {
                slots[index]?.isIsolatedMarginLine = true
            }
        }

        // 2. A word Vision cut in two is whole again.
        rejoinSplitWords(&slots, context: context)

        // 3. Figures leave the line stream, each with its caption, and
        //    come back as one item after the text above them. Before
        //    the labels below, so a figure's own numbers ("1200") never
        //    merge into its other labels.
        let (figures, captions) = OCRFigureLayout.extract(&slots, page: page, context: context)

        // 4. Lone labels join their text.
        absorbLabels(&slots, bodyHeight: context.bodyHeight)

        // 5. Column regions and their margins, from the lines left, labels
        //    merged and figures out (a chart's short labels, or a "•" read
        //    on its own, would make a column look like a table's), plus
        //    the captions: a caption is evidence of the margin like any
        //    long line (on a page with little text, the paragraphs left
        //    once it goes may have too few long lines of their own, and
        //    would lose their margin and get a line break per line).
        let kept = slots.indices.filter { slots[$0] != nil }
        let keptLines = kept.map { slots[$0]! } + captions
        var regions: [OCRRegion] = []
        let columns = columnRegions(keptLines, bodyHeight: context.bodyHeight, pageHeight: page.size.height)
        for (regionIndex, members) in columns.enumerated() {
            for member in members where member < kept.count { slots[kept[member]]?.region = regionIndex }
            let memberLines = members.map { keptLines[$0] }
            regions.append(OCRRegion(left: memberLines.map(\.x0).min() ?? 0, rightMargin: rightMargin(memberLines)))
        }

        // 6. Handwritten pages: bullets drawn by hand and read as letters
        //    ("D Seed trays") become "•" items when the page's geometry
        //    vouches for them. After the labels, so a look-alike Vision
        //    reported as its own line ("1") has joined its text.
        if page.isHandwritten {
            OCRHandDrawnBullets.recover(&slots, bodyHeight: context.bodyHeight)
        }

        // Back into the stream: surviving lines in their slots, tables
        // where they were, each figure after the line it follows.
        var prepared: [OCRLayoutItem] = figures.filter { $0.insertAfter == nil }.map { .figure($0.figure) }
        var lineIndex = 0
        for item in items {
            guard case .line = item else {
                prepared.append(item)
                continue
            }
            if let box = slots[lineIndex] { prepared.append(.line(box)) }
            prepared += figures.filter { $0.insertAfter == lineIndex }.map { .figure($0.figure) }
            lineIndex += 1
        }

        // 7. Labels Vision read ahead of the page's text go back to their
        //    rows.
        return OCRPreparedPage(items: placingLabelsReadAhead(prepared), regions: regions)
    }

    // MARK: - Labels read ahead

    /// The page's stream with the labels Vision read ahead put back where
    /// they sit: each before the first later line on or below its row
    /// (whose centre is not above the label's top), or last.
    ///
    /// Vision sometimes reads a column of margin labels ("Figure 3:", a
    /// clause number it didn't merge) before the page's text, then jumps
    /// back up to the top. Those labels are the page's first lines in
    /// Vision's order, all short (under
    /// OCRDocumentContext.minimumBodyLineLength characters), and the line
    /// after them lies wholly above every one of them. Nothing else
    /// moves, and only at the start of a page, so Vision's reading order
    /// stays as it is everywhere else (see the file header).
    ///
    /// Measured on the 66-page document whose words are images, before
    /// OCRLineEnds and OCRFigureLayout: on 8 pages; on 3 of them (two
    /// "Figure N:" labels and a clause number with a "/" Vision added
    /// after it) the label went into the
    /// middle of a sentence carried over from the page before, whose
    /// continuation, read after it, then started a paragraph of its own.
    ///
    /// Each kind of label has one owner, and this step comes last: a
    /// caption's "Figure N:" goes with its title (OCRFigureLayout), a
    /// clause number on its text's row joins it (absorbLabels, once
    /// OCRLineEnds has taken off a stroke Vision added, as in
    /// "4-2-7-1/"). This step moves only the short lines both leave at
    /// the top of the page. With both in place it moved nothing on that
    /// document in the run measured; it stays for the labels they can't
    /// place, such as a clause number whose end the ink check left as
    /// Vision read it.
    static func placingLabelsReadAhead(_ items: [OCRLayoutItem]) -> [OCRLayoutItem] {
        var labelCount = 0
        var highestTop = CGFloat.infinity             // the highest top among the labels
        for item in items {
            guard case .line(let line) = item else { return items }     // a table first: leave the page
            if labelCount > 0 && line.bottom <= highestTop { break }    // Vision jumped back above them
            guard line.text.count < OCRDocumentContext.minimumBodyLineLength else { return items }
            labelCount += 1
            highestTop = min(highestTop, line.top)
        }
        guard labelCount > 0, labelCount < items.count else { return items }

        var placed = Array(items.dropFirst(labelCount))
        for case .line(let label) in items.prefix(labelCount) {
            let row = placed.firstIndex { item in
                if case .line(let line) = item { return line.midY >= label.top }
                return false
            }
            placed.insert(.line(label), at: row ?? placed.endIndex)
        }
        return placed
    }

    // MARK: - Labels

    static func isLabel(_ text: String) -> Bool {
        OCRLayoutPatterns.lonelyLabel.matches(text)
    }

    /// Merges each lone label into the nearest text line to its right on
    /// the same row (see the label thresholds). The merged line keeps the
    /// TEXT line's slot in Vision's order and the label's slot empties.
    /// Each text line takes at most one label; nothing but labels is ever
    /// merged, so table cells and the other column of a page stay apart.
    /// `labels` picks the lines that count as labels (OCRFigureLayout
    /// passes its caption labels, "Figure 1:").
    static func absorbLabels(_ slots: inout [OCRBox?], bodyHeight: CGFloat,
                             labels: (String) -> Bool = isLabel) {
        let original = slots          // judge every pair on the unmerged lines
        var used = Set<Int>()
        for (labelIndex, label) in original.enumerated() {
            guard let label, labels(label.text) else { continue }

            var best: Int?
            for (index, candidate) in original.enumerated() {
                guard index != labelIndex, !used.contains(index), let candidate, !isLabel(candidate.text) else { continue }
                let overlap = min(label.bottom, candidate.bottom) - max(label.top, candidate.top)
                let shorter = min(label.height, candidate.height), taller = max(label.height, candidate.height)
                guard overlap >= labelMinimumOverlapFraction * shorter,
                      taller <= labelMaximumHeightRatio * shorter else { continue }
                let gap = candidate.x0 - label.x1
                guard gap >= -labelMaximumOverlapInBodyLines * bodyHeight,
                      gap <= labelMaximumGapInBodyLines * bodyHeight else { continue }
                if let current = best, let currentLine = original[current], currentLine.x0 <= candidate.x0 { continue }
                best = index
            }

            guard let textIndex = best, var merged = original[textIndex] else { continue }
            used.insert(labelIndex)
            used.insert(textIndex)
            merged.text = label.text + " " + textAfterLabel(label.text, merged.text)
            merged.x0 = label.x0
            merged.top = min(label.top, merged.top)
            merged.bottom = max(label.bottom, merged.bottom)
            slots[textIndex] = merged
            slots[labelIndex] = nil
        }
    }

    /// The text a label merges into, minus a "•" Vision invented between
    /// a clause number and its text. Measured on the failing document:
    /// Vision read clauses 2-6 and 8-1 as "2-6" plus "• Defined
    /// term: ...", which merged into "2-6 • Defined term ..."; the page
    /// has no bullet there, and a clause number before a bullet is not
    /// something documents print. Only "•" (the glyph Vision invents), so
    /// a numbered checkbox ("1. □ Yes") keeps its box; a bullet label
    /// merging into text keeps the text as it is.
    static func textAfterLabel(_ label: String, _ text: String) -> String {
        guard label.first?.isNumber == true, text.first == "•" else { return text }
        let rest = text.dropFirst().drop(while: \.isWhitespace)
        return rest.isEmpty ? text : String(rest)
    }

    // MARK: - Split words

    /// Rejoins a line with the next one in Vision's order when the two
    /// are halves of a word cut across one printed line (see the
    /// split-word threshold). The rejoined line keeps the first half's
    /// slot. Labels are left to absorbLabels.
    static func rejoinSplitWords(_ slots: inout [OCRBox?], context: OCRDocumentContext) {
        var previous: Int?                 // the slot of the last line kept
        for index in slots.indices {
            guard let b = slots[index] else { continue }
            defer { if slots[index] != nil { previous = index } }
            guard let aIndex = previous, let a = slots[aIndex], !isLabel(a.text), !isLabel(b.text),
                  a.text.last?.isLetter == true, b.text.first?.isLowercase == true else { continue }
            let overlap = min(a.bottom, b.bottom) - max(a.top, b.top)
            guard overlap >= labelMinimumOverlapFraction * min(a.height, b.height),
                  max(a.height, b.height) <= OCRLayout.largeTextHeightRatio * min(a.height, b.height),
                  abs(b.x0 - a.x1) <= splitWordMaximumGapInBodyLines * context.bodyHeight else { continue }
            // The cut word: the letters a ends with and b starts with.
            let tail = String(a.text.reversed().prefix(while: \.isLetter).reversed())
            let head = String(b.text.prefix(while: \.isLetter))
            guard context.vocabulary[(tail + head).lowercased()] != nil else { continue }

            var merged = a
            merged.text = a.text + b.text
            merged.x1 = max(a.x1, b.x1)
            merged.top = min(a.top, b.top)
            merged.bottom = max(a.bottom, b.bottom)
            merged.height = max(a.height, b.height)
            slots[aIndex] = merged
            slots[index] = nil
        }
    }

    // MARK: - Columns and margins

    /// Index lists into `lines`, one per region: [all lines] for a
    /// single-column page, otherwise the non-empty ones of [header,
    /// left column, right column, footer].
    static func columnRegions(_ lines: [OCRBox], bodyHeight: CGFloat, pageHeight: CGFloat) -> [[Int]] {
        let single = [Array(lines.indices)]
        guard lines.count >= columnMinimumLines,
              let minX = lines.map(\.x0).min(), let maxX = lines.map(\.x1).max(),
              maxX - minX > columnMinimumContentWidth else { return single }

        let contentWidth = maxX - minX, midline = minX + contentWidth / 2
        var left: [Int] = [], right: [Int] = [], spanning: [Int] = []
        for (index, line) in lines.enumerated() {
            if line.x1 <= midline + contentWidth * columnMidlineSlack {
                left.append(index)
            } else if line.x0 >= midline - contentWidth * columnMidlineSlack {
                right.append(index)
            } else {
                spanning.append(index)
            }
        }
        guard left.count >= columnMinimumLinesEach, right.count >= columnMinimumLinesEach,
              Double(left.count + right.count) >= columnMinimumShare * Double(lines.count) else { return single }

        let leftLines = left.map { lines[$0] }, rightLines = right.map { lines[$0] }
        // A clear gutter between the columns.
        let gutter = rightLines.map(\.x0).min()! - leftLines.map(\.x1).max()!
        guard gutter >= max(columnMinimumGutterInBodyLines * bodyHeight, columnMinimumGutterPoints) else { return single }
        // Similar widths, and lines that fill their column (not table cells).
        let leftWidth = leftLines.map(\.x1).max()! - leftLines.map(\.x0).min()!
        let rightWidth = rightLines.map(\.x1).max()! - rightLines.map(\.x0).min()!
        guard min(leftWidth, rightWidth) / max(leftWidth, rightWidth) >= columnMinimumWidthRatio,
              (OCRLayoutHelpers.median(leftLines.map(\.width)) ?? 0) >= columnMinimumFill * leftWidth,
              (OCRLayoutHelpers.median(rightLines.map(\.width)) ?? 0) >= columnMinimumFill * rightWidth
        else { return single }

        // Spanning lines (a title, a footer) only above or below, or in
        // the header and footer bands.
        let columnsTop = min(leftLines.map(\.top).min()!, rightLines.map(\.top).min()!)
        let columnsBottom = max(leftLines.map(\.bottom).max()!, rightLines.map(\.bottom).max()!)
        let bandHeight = OCRDocumentContext.marginBandFraction * pageHeight
        var header: [Int] = [], footer: [Int] = []
        for index in spanning {
            let line = lines[index]
            if line.bottom <= columnsTop + columnSpanningSlack || line.top < bandHeight {
                header.append(index)
            } else if line.top >= columnsBottom - columnSpanningSlack || line.bottom > pageHeight - bandHeight {
                footer.append(index)
            } else {
                return single
            }
        }
        return [header, left, right, footer].filter { !$0.isEmpty }
    }

    /// The region's right margin (see the margin thresholds), or nil.
    static func rightMargin(_ lines: [OCRBox]) -> CGFloat? {
        let edges = lines.filter { $0.text.count >= marginMinimumLineLength }.map(\.x1).sorted()
        guard edges.count >= marginMinimumLines else { return nil }
        let index = Int((marginPercentile * Double(edges.count - 1)).rounded())
        return edges[min(edges.count - 1, index)]
    }
}
