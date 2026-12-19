//
//  OCRLayoutJoins.swift
//  DistillCore
//
//  Step 2 of the OCR layout pass: the join ladder. For every pair of
//  consecutive lines a -> b it decides whether b continues a's
//  paragraph on the same line (a was wrapped), continues it on a new
//  line (a soft break), or starts a new block.
//
//  Vision reports one observation per printed line, so 2.1.1 emitted a
//  newline after every line: measured on the failing document, 225 of
//  its 584 lines ended in a false break in the middle of a sentence.
//  The ladder brought that to 2.
//
//  The rules run in a fixed order and the first that applies wins. The
//  order matters: e.g. a large vertical gap must break a paragraph even
//  between two right-to-left lines, and a bullet must start a new item
//  even if the line before it ran to the margin.
//

import Foundation
import CoreGraphics

/// How a line attaches to the line before it.
nonisolated enum OCRLineJoin: Sendable, Equatable {
    /// Same paragraph, same line: a was wrapped.
    case space
    /// Same paragraph, new line ("\n"): a ended early, but b isn't a new
    /// paragraph (an address, a short line in a list of names).
    case softBreak
    /// b starts a new block (a blank line in the Markdown).
    case paragraphBreak
}

nonisolated enum OCRJoinLadder {

    // MARK: - Thresholds

    /// Vision sometimes jumps back up the page (to a sidebar or the next
    /// column). A pitch below -0.5 body lines means b is above a, so it
    /// can't continue a's paragraph.
    static let maximumBackwardPitch: CGFloat = -0.5

    /// Two lines are a centred pair when both are narrower than 85% of
    /// their region, their centres line up within the alignment
    /// tolerance, and their left edges do NOT (otherwise they are simply
    /// left-aligned). Two more conditions, measured on the IEEE paper
    /// forced through OCR, where a centred section heading swallowed the
    /// paragraph under it on pages whose columns weren't detected (so
    /// the region was the whole page and every column line looked
    /// narrow):
    /// - b doesn't run to the margin (a centred line never does; "X.
    ///   FLOATING STRUCTURES" over a full column line did);
    /// - the two are the same text size, within 1.4x (a centred title's
    ///   lines are; "I. INTRODUCTION" over the first line of the
    ///   section, which a drop cap makes 3x taller, isn't).
    static let centredMaximumWidthFraction: CGFloat = 0.85

    /// A heading's second line may be a lowercase "hanging tail" when it
    /// starts no further right than this many characters past the
    /// heading's left edge ("3-1 This rule covers the" / "members
    /// who..."): then the "heading" was really a numbered clause.
    static let hangingTailCharacters: CGFloat = 4

    /// "Full" line: a reaches the margin minus the space b's first word
    /// would have needed (its characters plus 2, at a's glyph width),
    /// minus 0.3 body lines of slack for ragged OCR boxes. If b's first
    /// word would have fitted on a's line, a was not wrapped.
    static let fullLineExtraCharacters: CGFloat = 2
    static let fullLineSlackInBodyLines: CGFloat = 0.3

    /// Rule 4: a line ending in one of these ends its item, even when it
    /// runs to the margin. Not ":": what a colon introduces may read like
    /// an item. Measured on a handwritten lecture page: a bullet ending
    /// in " :" over a formula Vision read as "(2) = ..." lost the formula
    /// from its bullet with ":" in the set. Not ".": prose that fills its
    /// line may end in an abbreviation ("... chaired by Dr." / "J. Smith,
    /// who ...") or a sentence, and go on with a line that opens with an
    /// initial or a range ("E. coli", "3-5 km"); with the period in the
    /// set, those paragraphs were cut in two. On the 66-page document
    /// whose words are images, its 22-page annex and three handwritten
    /// lecture documents, ". ! ? ;" and "! ? ;" gave the same output; the
    /// semicolon stays for "(a) ...;" / "(b) ..." clauses.
    static let itemEndMarks: Set<Character> = ["!", "?", ";"]

    /// Rule 0 reads a line's first and last characters past these.
    static let openingMarks: Set<Character> = ["(", "[", "\"", "'", "“", "‘"]
    static let closingMarks: Set<Character> = [")", "]", "\"", "'", "”", "’"]

    // MARK: - The ladder

    /// How `b` attaches to `a`, the last line of `block`. `bMarker` and
    /// `bHeadingLevel` describe b (see OCRBlockClassifier); `regions`
    /// maps a page number to its column regions.
    static func join(_ a: OCRBox, _ b: OCRBox, block: OCRLayoutBlock,
                     bMarker: OCRLineMarker?, bHeadingLevel: Int?,
                     regions: [Int: [OCRRegion]], context: OCRDocumentContext) -> OCRLineJoin {
        let regionA = region(of: a, in: regions), regionB = region(of: b, in: regions)
        let tolerance = OCRLayout.alignTolerance * context.bodyHeight
        let aEndsSentence = a.text.last.map { ".!?:;".contains($0) } ?? false

        // Rule 0, page or column change: b continues a only as the rest
        // of a wrapped sentence (a ran to its margin and ends without
        // punctuation), only if b is no item or heading, only onto the
        // very next page (a text-layer page in between breaks it), and
        // never into or out of a lone header or footer line (on a
        // document too short for running-header removal, page 2's
        // header would otherwise end page 1's last paragraph).
        //
        // Measured on the 66-page document whose words are images, whose
        // paragraphs were split at page breaks:
        //   • A b that starts with a plain lowercase word goes on with a's
        //     sentence, so a's final period doesn't stop it (Vision's
        //     period after a page's last word, or "e.g."). Not a word with
        //     a capital in it: a paragraph may open with a name ("macOS",
        //     "iPad").
        //   • b may stand alone at the top of the next page when it starts
        //     in lowercase and ends a sentence: a paragraph's last line. A
        //     running header rarely starts in lowercase, and one that does
        //     ("www.example.org", "draft for comment") ends without a
        //     period. Not a first line set a little apart from the next
        //     that runs to the margin (one such paragraph stayed split on
        //     that document): a lowercase running header set across the
        //     text's full width looks the same, and joining it would put it
        //     inside page 1's sentence.
        //   • A short b (under minimumBodyLineLength characters) that
        //     starts with a capital (not a digit, a quote or a bracket) and
        //     doesn't end a sentence is a label or a heading, not the last
        //     words of a's paragraph: on the same document, a figure's
        //     four-letter label at the top of the page after a figure
        //     caption; in handwritten lecture notes, one- to four-word
        //     headings at the top of the next page.
        // Otherwise quotes and brackets don't count as b's first or last
        // character ("(see Annex B)", "the “Blue Line.”"). They do count
        // as a's last, as in 2.2.0: a full line ending ".”" or ".)" goes
        // on onto the next page (in mid-paragraph, the commoner case,
        // that is right; after a paragraph's last line, it joins the
        // next paragraph, as 2.2.0 did).
        guard a.page == b.page, a.region == b.region else {
            let nextPage = b.page == a.page || b.page == a.page + 1
            let bFirstWord = b.text.drop { Self.openingMarks.contains($0) }.prefix { !$0.isWhitespace }
            let bStartsLowercase = bFirstWord.first?.isLowercase ?? false
            let bStartsPlainWord = bStartsLowercase && !bFirstWord.contains { $0.isUppercase }
            let bEndsSentence = b.text.reversed().drop { Self.closingMarks.contains($0) }.first
                .map { ".!?".contains($0) } ?? false
            let bIsLabel = b.text.count < OCRDocumentContext.minimumBodyLineLength
                && (b.text.first?.isUppercase ?? false) && !bEndsSentence
            let bMayStandAlone = !b.isIsolatedMarginLine
                || (bStartsLowercase && b.page == a.page + 1 && bEndsSentence)
            let continues = nextPage && (!aEndsSentence || bStartsPlainWord) && !bIsLabel
                && isFull(a, before: b, margin: regionA.rightMargin, context: context)
                && bMarker == nil && bHeadingLevel == nil && block.headingLevel == nil
                && !a.isIsolatedMarginLine && bMayStandAlone
            return continues ? .space : .paragraphBreak
        }

        // Pitch: centre-to-centre distance in body-line heights. Large
        // text (a title) is measured in its own line height instead.
        var lineHeight = context.bodyHeight
        if a.height >= OCRLayout.largeTextHeightRatio * context.bodyHeight {
            lineHeight = max(lineHeight, (a.height + b.height) / 2)
        }
        let pitch = (b.midY - a.midY) / lineHeight

        let aIsFull = isFull(a, before: b, margin: regionB.rightMargin, context: context)
        let aIsFirstLine = block.lines.count == 1
        let bStartsLowercase = b.text.first?.isLowercase ?? false
        let bIsOutdented = b.x0 < a.x0 - tolerance
        let bIsIndented = b.x0 > a.x0 + tolerance
        let bothNarrow = regionB.width.map {
            a.width < centredMaximumWidthFraction * $0 && b.width < centredMaximumWidthFraction * $0
        } ?? true
        let sameSize = max(a.height, b.height) <= OCRLayout.largeTextHeightRatio * min(a.height, b.height)
        let bRunsToMargin = regionB.rightMargin.map { b.x1 >= $0 - tolerance } ?? false
        let isCentredPair = bothNarrow && sameSize && !bRunsToMargin
            && abs((a.x0 + a.x1) / 2 - (b.x0 + b.x1) / 2) <= tolerance
            && abs(a.x0 - b.x0) > tolerance

        // Rule 1, gap: lines far apart are different paragraphs.
        if pitch > context.paragraphPitch { return .paragraphBreak }

        // Rule 2, right-to-left text: the indent rules below compare left
        // edges, which only works for left-to-right text, so keep RTL
        // line breaks as they are.
        if OCRLayoutHelpers.isRightToLeft(a.text) || OCRLayoutHelpers.isRightToLeft(b.text) { return .softBreak }

        // Rule 3, strong bullet ("•"): always a new item.
        if case .bullet(strong: true, _) = bMarker { return .paragraphBreak }

        // Rule 4, weak bullet ("-", "o"), numbered item ("1-"), clause
        // number ("4-12 Term: ...") or capital-letter item ("C. ..."): a
        // new item unless a ran to the margin and b isn't outdented (then
        // the "marker" is a hyphen or number that wrapped to the line
        // start). A line that ends a sentence or a clause (itemEndMarks)
        // doesn't wrap that way: after it, b starts an item even when a
        // filled its line. Measured on the 66-page document whose words
        // are images: a question's part "(c) ...?" ran to the margin and
        // its "(d)" joined it; a "C. ..." item went on from "B. ...; and"
        // with a soft break; and one numbered definition went on from the
        // one before it (which ends without a period) with a soft break,
        // so Rule 9 then cut it from its own second line.
        // Clause numbers and capital letters count here only, not as
        // markers (OCRBlockClassifier.marker): across a page break, Rule 0
        // can't tell a new clause from a range ("5-10 MHz") that wrapped.
        // And only after a block that is itself an item or a clause: an
        // initial after a closing line ("Yours sincerely," / "J. Smith")
        // or a range in an address block isn't a new item.
        let aEndsItem = a.text.last.map { Self.itemEndMarks.contains($0) } ?? false
        let blockIsItem = block.marker != nil
            || block.lines.first.map { OCRLayoutPatterns.clauseStart.prefixMatch(in: $0.text) != nil } ?? false
        let bStartsClause = blockIsItem && OCRLayoutPatterns.clauseStart.prefixMatch(in: b.text) != nil
        if (bMarker != nil || bStartsClause) && (!aIsFull || aEndsItem || bIsOutdented) {
            return .paragraphBreak
        }

        // Rule 5, b is a numbered heading: it starts its own block.
        if bHeadingLevel != nil { return .paragraphBreak }

        // Rule 6, a is a numbered heading: the heading ends with its
        // line, unless b is a centred continuation of a centred heading
        // or a lowercase hanging tail (then a was a numbered clause, and
        // classification won't make it a heading).
        if block.headingLevel != nil, aIsFirstLine, !isCentredPair {
            let isHangingTail = bStartsLowercase && b.x0 >= a.x0 - tolerance
                && b.x0 <= a.x0 + hangingTailCharacters * context.charWidth
            if !isHangingTail { return .paragraphBreak }
        }

        // Rule 7, backward jump: b is above a.
        if pitch < maximumBackwardPitch { return .paragraphBreak }

        // Rule 7b, same row: Vision split one printed line in two (a form
        // label and its value, two cells of a table it didn't detect).
        // Keep the split as a line break; the edge rules below would
        // otherwise read b's left edge as an indent and start a new
        // paragraph between a label and its value.
        if isOnSameRow(a, b, context: context) { return .softBreak }

        // Rule 8, centred pair (a title over two lines, a centred note):
        // joined if a was wrapped, else its line break is kept.
        if isCentredPair { return aIsFull ? .space : .softBreak }

        // Rule 9, alignment: from the third line on, the lines of a
        // paragraph share a left edge. (The second line may differ: a
        // first-line indent or a hanging indent.)
        if !aIsFirstLine && (bIsOutdented || bIsIndented) { return .paragraphBreak }

        // Rule 10, a stopped short of the margin: a new paragraph if a
        // ends a sentence and b starts like one; otherwise a soft break.
        if !aIsFull {
            let bStartsSentence = b.text.first.map { $0.isUppercase || $0.isNumber } ?? false
            return aEndsSentence && bStartsSentence ? .paragraphBreak : .softBreak
        }

        // Rule 11: a was wrapped, b continues it.
        return .space
    }

    /// Whether line `a` was wrapped: b's first word could not have fitted
    /// in the space left before the right margin. Never full without a
    /// margin.
    static func isFull(_ a: OCRBox, before b: OCRBox, margin: CGFloat?, context: OCRDocumentContext) -> Bool {
        guard let margin else { return false }
        let glyphWidth = a.width / CGFloat(max(1, a.text.count))
        let firstWordLength = CGFloat(b.text.split(separator: " ").first?.count ?? 0)
        let neededSpace = glyphWidth * (firstWordLength + fullLineExtraCharacters)
            + fullLineSlackInBodyLines * context.bodyHeight
        return a.x1 >= margin - neededSpace
    }

    /// Whether b continues a's printed line: their heights overlap by at
    /// least half the shorter one (the same test as label absorption),
    /// and b starts where a ends or further right (allowing half a line
    /// of overlap, since Vision pads its boxes).
    static func isOnSameRow(_ a: OCRBox, _ b: OCRBox, context: OCRDocumentContext) -> Bool {
        let overlap = min(a.bottom, b.bottom) - max(a.top, b.top)
        return overlap >= OCRLayoutPreparation.labelMinimumOverlapFraction * min(a.height, b.height)
            && b.x0 >= a.x1 - OCRLayoutPreparation.labelMaximumOverlapInBodyLines * context.bodyHeight
    }

    private static func region(of line: OCRBox, in regions: [Int: [OCRRegion]]) -> OCRRegion {
        guard let pageRegions = regions[line.page], pageRegions.indices.contains(line.region) else {
            return OCRRegion(left: 0, rightMargin: nil)
        }
        return pageRegions[line.region]
    }
}
