//
//  OCRLayout.swift
//  DistillCore
//
//  Rebuilds Markdown structure on OCR'd PDF pages: paragraphs instead of
//  one line per printed line, numbered headings, nested bullet lists,
//  and no page furniture (page numbers, running headers and footers,
//  watermarks). Text-layer pages never come here and are unchanged.
//
//  Measured on the failing 22-page document (all pages OCR'd), against
//  a hand-checked reference: block-boundary F1 0.597 -> 0.994 (false
//  mid-sentence line breaks 225 -> 2), 28 headings found with no false
//  ones, the nested option lists rebuilt exactly. Every word is kept
//  except furniture. On text PDFs forced through OCR, reading order was
//  unchanged (8 documents; the two slide decks lose only their slide
//  footers and numbers). Cost: under 0.1 s per document.
//
//  The pass is pure: Vision boxes in, Markdown out, no PDFKit or Vision.
//  Its steps, in order:
//
//    -. OCRPageOrientation: pages whose text runs sideways or upside
//       down are turned upright (geometry only).
//    0. OCRDocumentContext.build: document-wide facts (body size,
//       furniture, paragraph spacing, hyphenation lexicon).
//    1. OCRLayoutPreparation: per page, drop furniture, merge lone
//       labels, find column regions. Vision's reading order is kept.
//    2. OCRJoinLadder: join consecutive lines into blocks.
//    3. List nesting (below), then OCRBlockClassifier: what each block is.
//    4. OCRBlockRenderer: Markdown.
//
//  Stage 2's tables pass through verbatim, with blank lines around them;
//  a table always ends the paragraph and the list before it.
//
//  The output must NOT go through PDFConverter.cleanPageText: that trims
//  every line, which would strip the list indentation.
//

import Foundation
import CoreGraphics

/// A paragraph, heading, list item or table being assembled.
nonisolated struct OCRLayoutBlock: Sendable {
    /// The page the block starts on. A paragraph that continues onto the
    /// next page is emitted whole on this page.
    var page: Int
    var lines: [OCRBox] = []
    /// joins[i] attaches lines[i + 1] to lines[i].
    var joins: [OCRLineJoin] = []
    /// The numbered-heading level of the first line, if it reads as one.
    var headingLevel: Int?
    /// The bullet or number the first line starts with.
    var marker: OCRLineMarker?
    /// Nesting depth (0 = top level) when the block is a bulleted item.
    var listLevel: Int?
    /// A finished Markdown table from stage 2 (then `lines` is empty).
    var table: String?
    /// A figure (then `lines` is empty).
    var figure: OCRFigure?
}

nonisolated enum OCRLayout {

    /// Kill switch. Set to false to go back to stage 2's output (one
    /// line per Vision line, tables included) without touching anything
    /// else. Not a user setting: the pass only ever adds structure.
    static let isEnabled = true

    // MARK: - Shared thresholds

    /// Left edges within 0.6 body-line heights are "aligned". Vision's
    /// boxes jitter by a few points from line to line; real indents in
    /// the measured documents were at least one line height.
    static let alignTolerance: CGFloat = 0.6

    /// Text at least 1.4x the body line height is large (a title). Used
    /// for size headings and to measure a title's line spacing in its
    /// own size.
    static let largeTextHeightRatio: CGFloat = 1.4

    // MARK: - Entry point

    /// Markdown for every OCR'd page of one document, in the same order
    /// as `pages` (which must be in page order). Pages are laid out in
    /// runs of consecutive page numbers: a paragraph or list can carry
    /// over from one OCR'd page to the next, never across a text-layer
    /// page.
    static func markdown(for pages: [OCRLayoutPage]) -> [String] {
        guard !pages.isEmpty else { return [] }
        // Sideways and upside-down pages first turn upright, so every
        // later step sees text reading left to right.
        let pages = pages.map(OCRPageOrientation.upright)
        let context = OCRDocumentContext.build(from: pages)

        var output: [String] = []
        var run: [OCRLayoutPage] = []
        for page in pages {
            if let last = run.last, page.number != last.number + 1 {
                output += markdown(run: run, context: context)
                run = []
            }
            run.append(page)
        }
        output += markdown(run: run, context: context)
        return output
    }

    /// One Markdown string per page of a run of consecutive pages.
    static func markdown(run pages: [OCRLayoutPage], context: OCRDocumentContext) -> [String] {
        // Step 1: prepare each page.
        var stream: [OCRLayoutItem] = []
        var regions: [Int: [OCRRegion]] = [:]
        for page in pages {
            let prepared = OCRLayoutPreparation.prepare(page, context: context)
            stream += prepared.items
            regions[page.number] = prepared.regions
        }

        // Steps 2-4.
        var blocks = buildBlocks(stream, regions: regions, context: context)
        let pageWidths = Dictionary(pages.map { ($0.number, $0.size.width) }, uniquingKeysWith: { first, _ in first })
        assignListLevels(&blocks, pageWidths: pageWidths, context: context)
        let kinds = classify(blocks, context: context)
        let perPage = render(blocks, kinds: kinds, context: context)
        return pages.map { (perPage[$0.number] ?? []).joined(separator: "\n\n") }
    }

    // MARK: - Step 2: blocks

    private static func buildBlocks(_ stream: [OCRLayoutItem], regions: [Int: [OCRRegion]],
                                    context: OCRDocumentContext) -> [OCRLayoutBlock] {
        var blocks: [OCRLayoutBlock] = []
        var previousLine: OCRBox?          // nil at the start and right after a table
        // Figures wait here until the block being built ends, so one
        // that sits where a paragraph runs on (a figure at the top of the
        // next page) comes after the paragraph instead of inside it. The
        // line before the figure stays previousLine for the same reason.
        // Not a caption with no figure on its page: it stands where
        // Vision read it, as in 2.2.0 (OCRFigure.standsWhereRead).
        var heldFigures: [OCRLayoutBlock] = []
        for item in stream {
            switch item {
            case .figure(let figure) where figure.standsWhereRead:
                blocks += heldFigures
                heldFigures = []
                blocks.append(OCRLayoutBlock(page: figure.page, figure: figure))
                previousLine = nil

            case .figure(let figure):
                heldFigures.append(OCRLayoutBlock(page: figure.page, figure: figure))

            case .table(let markdown, let page):
                blocks += heldFigures
                heldFigures = []
                blocks.append(OCRLayoutBlock(page: page, table: markdown))
                previousLine = nil

            case .line(let line):
                let region = regions[line.page].flatMap { $0.indices.contains(line.region) ? $0[line.region] : nil }
                let marker = OCRBlockClassifier.marker(line.text)
                let headingLevel = OCRBlockClassifier.numberedHeadingLevel(line.text, page: line.page, box: line,
                                                                            region: region, context: context)
                var join = OCRLineJoin.paragraphBreak
                if let previousLine, let current = blocks.last {
                    join = OCRJoinLadder.join(previousLine, line, block: current, bMarker: marker,
                                              bHeadingLevel: headingLevel, regions: regions, context: context)
                }
                if join == .paragraphBreak {
                    blocks += heldFigures
                    heldFigures = []
                    blocks.append(OCRLayoutBlock(page: line.page, lines: [line],
                                                 headingLevel: headingLevel, marker: marker))
                } else {
                    blocks[blocks.count - 1].lines.append(line)
                    blocks[blocks.count - 1].joins.append(join)
                }
                previousLine = line
            }
        }
        return blocks + heldFigures
    }

    // MARK: - Step 3: lists and kinds

    /// Nesting for each run of bulleted blocks, from a stack of the
    /// indents seen so far: a bullet further right than the top of the
    /// stack (by more than the alignment tolerance) goes one level
    /// deeper; one further left pops back to the level it lines up with.
    /// So a list that starts deep in the page is still level 0, and
    /// never turns into a 4-space Markdown code block.
    ///
    /// A list carries on across a page break (the failing document's
    /// Options 1-6 run over three pages), but only onto a page of the same
    /// width: indents on a landscape page can't be compared with those
    /// on a portrait one (measured on the word-image fixture, whose
    /// rotated last page otherwise nested its items two levels deep).
    private static func assignListLevels(_ blocks: inout [OCRLayoutBlock], pageWidths: [Int: CGFloat],
                                         context: OCRDocumentContext) {
        let tolerance = alignTolerance * context.bodyHeight
        var indents: [CGFloat] = []
        var listPageWidth: CGFloat?
        for index in blocks.indices {
            guard case .bullet = blocks[index].marker, let first = blocks[index].lines.first else {
                indents = []                   // any other block ends the list
                continue
            }
            let pageWidth = pageWidths[first.page]
            if pageWidth != listPageWidth { indents = [] }
            listPageWidth = pageWidth
            let x = first.x0
            while let last = indents.last, last > x + tolerance { indents.removeLast() }
            if indents.isEmpty || x > indents.last! + tolerance { indents.append(x) }
            blocks[index].listLevel = indents.count - 1
        }
    }

    private static func classify(_ blocks: [OCRLayoutBlock], context: OCRDocumentContext) -> [OCRBlockKind] {
        let kinds = blocks.map { OCRBlockClassifier.kind(of: $0, context: context) }

        // Sibling guard: two adjacent numbered headings of the same level
        // with nothing between them ("1. Apples" / "2. Pears") are a list,
        // not headings. Judged on the kinds as first classified, so in a
        // run of three or more siblings every one is demoted.
        var guarded = kinds
        for index in kinds.indices.dropLast() {
            guard case .heading(let level) = kinds[index], case .heading(let nextLevel) = kinds[index + 1],
                  level == nextLevel,
                  blocks[index].headingLevel != nil, blocks[index + 1].headingLevel != nil else { continue }
            guarded[index] = .paragraph
            guarded[index + 1] = .paragraph
        }
        return guarded
    }

    // MARK: - Step 4: Markdown per page

    /// Each page's rendered blocks. Blocks are separated by blank lines,
    /// except consecutive list items, which form one tight list, even
    /// across a page break (the items after the break stay with the
    /// page the list started on).
    private static func render(_ blocks: [OCRLayoutBlock], kinds: [OCRBlockKind],
                               context: OCRDocumentContext) -> [Int: [String]] {
        var perPage: [Int: [String]] = [:]
        var openListPage: Int?               // the page holding the list being written
        for (block, kind) in zip(blocks, kinds) {
            let text = OCRBlockRenderer.render(block, as: kind, context: context)
            let isListItem: Bool
            if case .listItem = kind { isListItem = true } else { isListItem = false }

            if isListItem, let page = openListPage, var parts = perPage[page], !parts.isEmpty {
                parts[parts.count - 1] += "\n" + text
                perPage[page] = parts
            } else {
                perPage[block.page, default: []].append(text)
                openListPage = isListItem ? block.page : nil
            }
        }
        return perPage
    }
}
