//
//  OCRLayoutBlocks.swift
//  DistillCore
//
//  Steps 3 and 4 of the OCR layout pass: decide what each assembled
//  block is (paragraph, heading, list item, table) and write it as
//  Markdown.
//
//  Headings are deliberately conservative. Measured on the failing
//  document (30 reference headings): the brief's bare-regex rule
//  ("^\d+\. " -> ##) predicted 45 headings with precision 0.53, and
//  79 with precision 0.34 once paragraphs were rebuilt, because clauses
//  like "2-1 Term: ..." match it. The gated rules here found
//  28 with precision 1.00 (recall 0.93: the two misses are headings set
//  in bold at body size, which no geometry separates from body text).
//

import Foundation
import CoreGraphics

/// What a line starts with.
nonisolated enum OCRLineMarker: Sendable, Equatable {
    /// A bullet; `body` is the item's text after it. Strong bullets
    /// ("•") are never anything else; weak ones ("-", "o") only in
    /// context (OCRLayoutPatterns.weakBullet).
    case bullet(strong: Bool, body: String)
    /// A numbered or lettered item: "1.", "2-", "(a)".
    case numbered
}

/// What a finished block is.
nonisolated enum OCRBlockKind: Sendable, Equatable {
    case paragraph
    case heading(level: Int)
    case listItem(level: Int)
    case table
    case figure
}

nonisolated enum OCRBlockClassifier {

    // MARK: - Thresholds

    /// Numbered headings: 3-90 characters, at most 10 words. Longer
    /// "headings" were numbered clauses in every case measured.
    static let headingMinimumCharacters = 3
    static let headingMaximumCharacters = 90
    static let headingMaximumWords = 10
    /// A heading line wider than 60% of its region is a clause, unless
    /// it is centred: its centre within 1.2 body lines of the region's
    /// centre and its start at least 2 body lines in from the left.
    static let headingMaximumWidthFraction: CGFloat = 0.6
    static let centredHeadingToleranceInBodyLines: CGFloat = 1.2
    static let centredHeadingMinimumIndentInBodyLines: CGFloat = 2
    /// "8-2-1" is depth 3 and becomes "####". Markdown stops at six.
    static let maximumHeadingLevel = 6
    /// A section the document's outline confirms (its first sub-clause
    /// comes next, see OCRDocumentOutline) may have a title as long as
    /// two heading lines (180 characters, 20 words), and it has no width
    /// gate: a line that runs to the margin wraps, and its two lines are
    /// judged together (kind(of:)). Measured on the 66-page consultation:
    /// its longest section title has 18 words and 112 characters over two
    /// lines; three others fit the word limit but fill 60-69% of the
    /// text column with their clause number.
    static let sectionTitleLines = 2

    /// Size-based ("#") headings need ALL of these. Measured on the
    /// failing document and the regression set: height alone flagged a
    /// diagram label and garbled handwriting; adding glyph width and the
    /// letter share removed them, and equations ("2 = ...") failed the
    /// letters test.
    /// - at least 1.4x the body line height (OCRLayout.largeTextHeightRatio)
    /// - glyphs at least 1.15x the body's character width
    /// - at least 70% letters
    /// - at least 2 words of 3+ letters, at most 20 words, at most 3 lines
    static let sizeHeadingMinimumGlyphRatio: CGFloat = 1.15
    static let sizeHeadingMinimumLetterShare = 0.7
    static let sizeHeadingMinimumWords = 2
    static let sizeHeadingMaximumWords = 20
    static let sizeHeadingMaximumLines = 3

    // MARK: - Markers

    /// The bullet or number a line starts with, if any.
    static func marker(_ text: String) -> OCRLineMarker? {
        for (pattern, isStrong) in [(OCRLayoutPatterns.strongBullet, true), (OCRLayoutPatterns.weakBullet, false)] {
            if let match = pattern.prefixMatch(in: text), let range = Range(match.range, in: text) {
                return .bullet(strong: isStrong, body: String(text[range.upperBound...]))
            }
        }
        return OCRLayoutPatterns.numberedItem.prefixMatch(in: text) != nil ? .numbered : nil
    }

    // MARK: - Numbered headings

    /// The heading level of a numbered section title: "1. Introduction"
    /// -> 2, "8-2 Storage Rules" -> 3, "8-2-1 ..." -> 4, "IV. RESULTS" -> 2.
    /// Nil when it isn't one. With a `box` and `region`, the width gate
    /// applies too.
    static func numberedHeadingLevel(_ text: String, page: Int, box: OCRBox?, region: OCRRegion?,
                                     context: OCRDocumentContext) -> Int? {
        let title = text.trimmingCharacters(in: .whitespaces)
        let standing = context.outline.standing(of: title, page: page)
        let titleLines = standing == .section ? sectionTitleLines : 1
        guard (headingMinimumCharacters...headingMaximumCharacters * titleLines).contains(title.count),
              let last = title.last, !".,;:?!".contains(last),     // a sentence or a lead-in, not a title
              OCRLayoutPatterns.twoLetters.matches(title),
              OCRLayoutPatterns.caption.prefixMatch(in: title) == nil,
              title.split(separator: " ").count <= headingMaximumWords * titleLines else { return nil }

        if let box, let region, standing == .section {
            // A section's title may be wide, but a line that runs to the
            // margin wraps: its next line is part of the title.
            if let margin = region.rightMargin, box.x1 >= margin - OCRLayout.alignTolerance * context.bodyHeight {
                return nil
            }
        } else if let box, let region, let regionWidth = region.width,
                  box.width > headingMaximumWidthFraction * regionWidth {
            let regionCentre = region.left + regionWidth / 2
            let isCentred = abs((box.x0 + box.x1) / 2 - regionCentre) <= centredHeadingToleranceInBodyLines * context.bodyHeight
                && box.x0 > region.left + centredHeadingMinimumIndentInBodyLines * context.bodyHeight
            guard isCentred else { return nil }
        }

        if let match = OCRLayoutPatterns.sectionNumber.prefixMatch(in: title),
           let numberRange = Range(match.range(at: 1), in: title),
           let titleRange = Range(match.range, in: title) {
            let depth = title[numberRange].split(whereSeparator: { $0 == "." || $0 == "-" }).count
            let trailing = Range(match.range(at: 2), in: title).map { String(title[$0]) }
            if standing == nil {
                // Without the outline's backing, a title must start with
                // a capital ("2-1 4G: ..." is a clause), and a single
                // number needs its period: "3 Foo", "1) foo" and "7- Should
                // the ferry" are list items and questions far more often
                // than headings.
                let titleStartsWithDigit = title[titleRange.upperBound...].first?.isNumber ?? false
                if titleStartsWithDigit || trailing == "-" || (depth == 1 && trailing != ".") { return nil }
            }
            return min(maximumHeadingLevel, depth + 1)
        }
        if OCRLayoutPatterns.romanSection.prefixMatch(in: title) != nil { return 2 }
        return nil
    }

    // MARK: - Block kinds

    static func kind(of block: OCRLayoutBlock, context: OCRDocumentContext) -> OCRBlockKind {
        if block.table != nil { return .table }
        if block.figure != nil { return .figure }
        if let level = block.listLevel { return .listItem(level: level) }
        if block.lines.count == 1, let level = block.headingLevel { return .heading(level: level) }

        // A numbered heading over two lines. The join ladder only lets a
        // centred continuation through, so the second line is not a
        // lowercase tail; but a section the outline confirms may wrap
        // anywhere ("...for the" / "harbour ferries)"), since its
        // first line had no heading level to stop the join.
        if block.lines.count == 2,
           context.outline.standing(of: block.lines[0].text, page: block.lines[0].page) == .section
            || !(block.lines[1].text.first?.isLowercase ?? false),
           OCRLayoutPatterns.headingStart.prefixMatch(in: block.lines[0].text) != nil,
           let level = numberedHeadingLevel(block.lines[0].text + " " + block.lines[1].text, page: block.lines[0].page,
                                            box: nil, region: nil, context: context) {
            return .heading(level: level)
        }
        if isSizeHeading(block, context: context) { return .heading(level: 1) }
        return .paragraph
    }

    /// Title-sized text: see the size-heading thresholds.
    private static func isSizeHeading(_ block: OCRLayoutBlock, context: OCRDocumentContext) -> Bool {
        guard block.lines.count <= sizeHeadingMaximumLines, block.marker == nil else { return false }
        let text = block.lines.map(\.text).joined(separator: " ")
        let words = text.split(separator: " ")
        guard words.count <= sizeHeadingMaximumWords,
              words.filter({ $0.filter(\.isLetter).count >= 3 }).count >= sizeHeadingMinimumWords,
              let last = text.last, !".,;?!".contains(last),
              OCRLayoutPatterns.caption.prefixMatch(in: text) == nil else { return false }

        let visible = text.filter { !$0.isWhitespace }
        guard Double(visible.filter(\.isLetter).count) >= sizeHeadingMinimumLetterShare * Double(visible.count) else {
            return false
        }
        let glyphWidths = block.lines.filter { $0.text.count >= 4 }.map { $0.width / CGFloat($0.text.count) }
        guard let glyphWidth = OCRLayoutHelpers.median(glyphWidths),
              glyphWidth >= sizeHeadingMinimumGlyphRatio * context.charWidth,
              let height = OCRLayoutHelpers.median(block.lines.map(\.height)) else { return false }
        return height >= OCRLayout.largeTextHeightRatio * context.bodyHeight
    }
}

nonisolated enum OCRBlockRenderer {

    /// The block as Markdown (without the blank lines between blocks).
    static func render(_ block: OCRLayoutBlock, as kind: OCRBlockKind, context: OCRDocumentContext) -> String {
        switch kind {
        case .table:
            return block.table ?? ""                  // stage 2's table, exactly as built
        case .figure:
            return block.figure.map(OCRFigureLayout.markdown) ?? ""
        case .heading(let level):
            return String(repeating: "#", count: level) + " "
                + joinedText(of: block, context: context).replacingOccurrences(of: "\n", with: " ")
        case .listItem(let level):
            // Two spaces per level; continuation lines align with the text.
            // Each line is escaped like a paragraph's: in a list item, a
            // continuation "- 2 dBm" would become a nested bullet and lose
            // its minus sign.
            let indent = String(repeating: "  ", count: level)
            return indent + "- " + escapingMarkdownSyntax(joinedText(of: block, context: context, droppingBullet: true))
                .replacingOccurrences(of: "\n", with: "\n" + indent + "  ")
        case .paragraph:
            return escapingMarkdownSyntax(joinedText(of: block, context: context))
        }
    }

    /// Each line that happens to start like Markdown syntax ("- 2 dBm",
    /// "# of units", "> 5 km", a lone "-" or "===" that would turn the
    /// line above into a heading) gets a backslash, so it stays text.
    static func escapingMarkdownSyntax(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                OCRLayoutPatterns.markdownSyntax.prefixMatch(in: String(line)) != nil ? "\\" + line : String(line)
            }
            .joined(separator: "\n")
    }

    /// The block's lines joined as the ladder decided: a space (or a
    /// rejoined hyphenation) for wrapped lines, "\n" for soft breaks.
    /// A list item's text starts after its bullet.
    private static func joinedText(of block: OCRLayoutBlock, context: OCRDocumentContext,
                                   droppingBullet: Bool = false) -> String {
        guard let first = block.lines.first else { return "" }
        var text = first.text
        if droppingBullet, case .bullet(_, let body) = block.marker { text = body }
        for (join, line) in zip(block.joins, block.lines.dropFirst()) {
            text = join == .softBreak ? text + "\n" + line.text : joinWrapped(text, line.text, context: context)
        }
        return text
    }

    /// Joins a wrapped line onto the text before it.
    ///
    /// A line-end hyphen is removed only when the joined word is
    /// attested (the language lexicon or elsewhere in the document) AND
    /// the hyphenated form never appears in the document. Otherwise the
    /// hyphen stays, with no space ("use-" + "cases" -> "use-cases",
    /// "4100-" + "4200" -> "4100-4200"). Measured against the reference
    /// or the text layer: right on 3/3 Word compounds in the failing
    /// document, 32/33 TeX hyphenations in the IEEE paper (always keeping
    /// the hyphen got 0/33), 4/4 and 2/2 on two more documents.
    static func joinWrapped(_ left: String, _ right: String, context: OCRDocumentContext) -> String {
        if let last = left.unicodeScalars.last, let next = right.unicodeScalars.first,
           OCRLayoutHelpers.isCJK(last) && OCRLayoutHelpers.isCJK(next) {
            return left + right                       // CJK is written without spaces
        }
        guard left.hasSuffix("-"), left.dropLast().last.map({ $0.isLetter || $0.isNumber }) == true else {
            return left + " " + right
        }
        if let parts = OCRDocumentContext.hyphenatedParts(left, right) {
            let joined = (parts.left + parts.right).lowercased()
            let hyphenated = (parts.left + "-" + parts.right).lowercased()
            let joinedIsAWord = context.lexiconWords.contains(joined) || context.vocabulary[joined] != nil
            if joinedIsAWord && context.vocabulary[hyphenated] == nil {
                return String(left.dropLast()) + right
            }
        }
        return left + right
    }
}
