//
//  OCRLineEnds.swift
//  DistillCore
//
//  Checks the last characters of each OCR'd line against the ink on the
//  page, where Vision is least reliable.
//
//  Vision's language model reads the end of a printed line as the end of
//  a sentence. Measured on a 66-page document whose words are all images
//  (every page OCR'd), against a hand-checked reference and the page
//  images: 21 line-final commas came out as periods (a sentence that
//  goes on in lowercase on the next line after "... the station."),
//  4 lines ended in a period the page doesn't have, 3 periods came out
//  as colons and one colon as a period, and 16 lines gained a character
//  that isn't there: a "|" ("near |"), an "l" or "i" after a short
//  word ("to" as "tol", "a" as "al"), a ")", or a "/" or second "1"
//  after a clause number ("4-2-7-1/", "4-2-9-11"; the "/" also kept the
//  number from joining its paragraph). Vision's own alternative readings
//  held the right mark for 10 of the 26 wrong ones. Re-reading a crop of
//  the line end got the marks right, but cost 60-100 ms a line, which
//  would double the document's OCR time.
//
//  The ink is unambiguous where Vision isn't, and cheap to read: a comma
//  hangs below the baseline, a period sits on it, a colon is two dots
//  stacked, and an "l" or "|" is a thin stroke. So the end of each line
//  is read straight from the render Vision read: blobs of pixels darker
//  than halfway between the line's paper and its ink, measured against
//  the line's own x-height and baseline. On that document this changed
//  48 lines, each to what the page shows, and no line it shouldn't (on a
//  22-page document from the same producer: 7, all right). On synthetic
//  pages in 14 fonts at 8-11 pt (2,236 lines, abbreviations such as
//  "et al." and "e.g." before lowercase lines included) it changed 23
//  line ends: 19 to the right text, 4 on lines Vision had garbled, none
//  from right to wrong. On 220 more synthetic pages in 29 typefaces (40
//  face and tracking variants) at 7-11 pt, bold and tightly tracked ones
//  among them (3,740 lines), it changed one line end, on a line Vision
//  had garbled; before the guards for letters that touch, a period
//  inside the glyph before it, and ink from the next line, it changed
//  45, taking real letters or periods off 32 ("tool" as "too", "etc."
//  as "etc"). Since then, type under about 10 pt isn't read at all
//  (minimumXHeight) and no period is dropped (dropsPeriods): in small or
//  light type a printed period can be too faint to see. On the two
//  documents it now changes 41-45 lines (by Vision's read) and 6, and
//  none on the 220 synthetic pages. Cost: about 0.1 ms a line.
//
//  Deliberately narrow:
//    • Only what Vision read at the very end of the line changes: a final
//      . , : or ; (replaced), or the last of a final run of thin
//      strokes (| l I i 1 / ) ]) when the page shows one fewer. A mark
//      Vision missed is never added: on a scan, a speck after a word
//      looks like a period.
//    • No mark is dropped, only replaced (dropsPeriods, a kill switch,
//      is off). With it on, a period with no ink at all is dropped only
//      when the next line starts with a lowercase letter, i.e. the
//      sentence runs on, and the last glyph doesn't end in a stub where
//      a period could have merged into it. At the end of a paragraph an
//      invented period is harmless (and the layout pass uses it to end
//      the paragraph). Other marks are never dropped: a small comma can
//      touch the letter before it.
//    • Type with an x-height of 14 px or more in the 216 dpi render
//      (about 10 pt) only: in smaller type a mark is a few pixels.
//    • Printed, upright, left-to-right text only, one glyph per
//      character. Anything unclear (low contrast, light text on a dark
//      ground, handwriting, letters that touch, a slanted or
//      right-to-left line, too few letters, a blob that is neither a dot
//      nor a comma, a rule beside the text, a line end that runs into
//      the line above or below or past the window) leaves the line as
//      Vision read it.
//

import Foundation
import CoreGraphics

nonisolated enum OCRLineEnds {

    /// Kill switch: false leaves every line as Vision read it.
    static let isEnabled = true

    /// Kill switch for dropping a period the ink doesn't show (see the
    /// header). Off: in light and ultra-light faces a printed period can
    /// be too faint to make a blob, and then it reads as no ink at all.
    /// With the true text on synthetic PDF pages, an ultra-light face at
    /// 10 pt lost 21 of its 42 abbreviation periods ("e.g." as "e.g").
    /// What it costs: the 5 periods Vision invented mid-sentence on the
    /// two words-as-images documents stay. The period drop and what only
    /// it reads (correctedText's nextLine, OCRInkEnding.lastGlyphEndsInStub
    /// and its stub thresholds; the stub isn't measured while this is off)
    /// stay behind the switch, for a measure that sees faint periods.
    static let dropsPeriods = false

    // MARK: - Thresholds

    /// The ink is read over the last stretch of the line, this many line
    /// heights wide: enough letters (about 15) for a steady x-height and
    /// baseline, little enough to stay cheap.
    static let windowWidthInLineHeights: CGFloat = 8

    /// How far past the right edge of Vision's box the window reaches, in
    /// line heights. Vision's box ends at or just past the last mark (a
    /// comma's right edge touched it); the next column or a box border
    /// further right must stay out.
    static let rightReachInLineHeights: CGFloat = 0.3

    /// Rows above and below the box that the window includes, in line
    /// heights: room for a comma's tail. A blob reaching the window's top
    /// or bottom edge belongs to the line above or below and is ignored.
    static let verticalMarginInLineHeights: CGFloat = 0.4

    /// The ink must be at least this much darker than the paper (grey
    /// levels 0-255), and the paper at least this light. Otherwise (faint
    /// text, light text on a dark ground) the end isn't read.
    static let minimumContrast = 80
    static let minimumPaperLevel = 160

    /// Blobs smaller than this many pixels are noise.
    static let minimumBlobPixels = 3

    /// Type with a smaller x-height than this, in pixels of the 216 dpi
    /// render (about 10 pt type in most faces), isn't read: its period or
    /// comma is a few pixels, too few to tell apart, and in a light face
    /// it falls below minimumBlobPixels. With the true text on synthetic
    /// PDF pages (16,800 lines in 30 faces at 6-10 pt) the check changed
    /// 447 line ends, every one wrongly: 426 in type under 14 px (most of
    /// them periods dropped, the rest marks swapped, "fill;" as "fill,"),
    /// and the 21 periods of dropsPeriods. The 56 line ends it changed on
    /// the two words-as-images documents measure 15-21 px.
    static let minimumXHeight: CGFloat = 14

    /// Blobs at least this fraction of the box height are letters, from
    /// which the x-height is taken: the 30th percentile of their heights,
    /// so it is the height of a, e, o... even when the end of the line is
    /// full of capitals and digits (then it is their height).
    static let letterMinimumHeightInLineHeights: CGFloat = 0.3
    static let xHeightPercentile = 0.3

    /// A blob column at least this many x-heights tall is a glyph; a
    /// shorter one is a mark. Measured: commas 0.3-0.47 x-heights,
    /// periods 0.15-0.2.
    static let glyphMinimumHeight: CGFloat = 0.7

    /// Printed text: the end of the line shows at least this many glyphs
    /// (a clause number such as "4-2-7-1" has four), and at least this
    /// fraction of them stand on one baseline (most glyphs end on it;
    /// descenders end lower). Measured: 98-99% of
    /// printed lines pass (median 0.94); in three handwritten lecture
    /// notes, whose marks are too varied for the shape tests below, the
    /// median is 0.45-0.5 and 10-14% of lines pass.
    static let minimumGlyphs = 4
    static let minimumOnBaselineFraction = 0.75

    /// Printed letters stand apart; handwritten ones lean into each
    /// other. At most this fraction of neighbouring glyphs may overlap
    /// horizontally. Measured on the lines that pass the baseline test:
    /// 99.6% of printed ones pass this too (the rest are figure labels
    /// with a "/"), 26 of 75 handwritten ones.
    static let maximumOverlappingFraction = 0.1

    /// ...and each glyph is one character: the window must show at least
    /// this many glyphs per letter or digit Vision read in it (the line's
    /// count, prorated to the window's share of its box). In bold or
    /// tightly tracked type, letters touch and a whole word is one blob:
    /// its height is then an ascender's, so it passes for a short letter,
    /// and a period that touches its letter vanishes into it. Measured:
    /// on the two words-as-images documents and three handwritten
    /// lecture documents (2,314 lines read), 1% of lines fall below 0.81,
    /// and the 56 lines the check changed there are all at 0.83 or more;
    /// on synthetic pages in 27 faces at 7-11 pt, bold and tightly
    /// tracked faces among them, the letters that touch read 0.22-0.74,
    /// and the check took real letters ("tool" as "too") and periods
    /// ("etc." as "etc") off those lines.
    static let minimumGlyphsPerLetter: CGFloat = 0.75

    /// A last "glyph" taller than this many x-heights is a rule or a box
    /// border beside the text, not a letter.
    static let maximumGlyphHeight: CGFloat = 2.2

    /// The first mark must start within this many x-heights of the last
    /// glyph; anything further away isn't this line's punctuation.
    static let maximumMarkGap: CGFloat = 0.8

    /// A period that touches the letter before it is a stub at the
    /// glyph's right end: ink no higher than this many x-heights above
    /// the baseline (periods measure 0.15-0.2, bold ones up to 0.3)...
    static let stubMaximumHeight: CGFloat = 0.4
    /// ...at least this many x-heights wide and, in its tallest pixel
    /// column, this tall (a serif's foot is thinner).
    static let stubMinimumSize: CGFloat = 0.12

    /// A glyph at most this many x-heights wide is a thin stroke (l, |,
    /// 1, ")", "/"; measured 0.1-0.4). One at least `stopperMinimumWidth`
    /// wide is certainly not one; in between, nothing is decided. One
    /// wider than `stopperMaximumWidth` is more than one letter (letters
    /// that touch, as in a typewriter face: "taxi" read as one blob), so
    /// what it ends with can't be told.
    static let strokeMaximumWidth: CGFloat = 0.45
    static let stopperMinimumWidth: CGFloat = 0.6
    static let stopperMaximumWidth: CGFloat = 2

    /// A glyph at most this fraction of the height of the line's tall
    /// letters (b, d, l, capitals: the median of the glyphs at least
    /// `tallGlyphMinimumHeight` x-heights tall) has no ascender, so it
    /// can't be, or hide, a tall stroke ("al" read as one blob would be
    /// ascender height). x-height over ascender height is 0.65-0.76 in
    /// common fonts. With no tall letters in sight, no glyph is short.
    static let shortGlyphMaximumHeight: CGFloat = 0.85
    static let tallGlyphMinimumHeight: CGFloat = 1.2
    /// ...and at most this many x-heights tall: a capital, an ascender or
    /// an i's dot makes a glyph taller (capitals are 1.3-1.5 x-heights),
    /// whatever the line's tall letters measure. In a monospace face a
    /// capital "I" is as wide as a letter and only 0.82 of the line's
    /// tall letters, so the test above alone read "Phase II" as "Phase"
    /// with two strokes added.
    static let shortGlyphMaximumXHeights: CGFloat = 1.25

    /// A gap at least this many x-heights wide between two glyphs is a
    /// word space. Measured on 20,000 gaps in print: letters 0.05-0.4
    /// apart, words 0.55 or more, almost nothing in between.
    static let wordSpaceMinimumWidth: CGFloat = 0.5

    /// Characters Vision adds at the end of a line where the page has
    /// none: thin vertical strokes.
    static let strokeCharacters: Set<Character> = ["|", "l", "I", "i", "1", "/", ")", "]"]

    // MARK: - Correction

    /// `lines` with each one's end checked against `image`, the render
    /// Vision read them from. Lines stay in order; only their text can
    /// change.
    static func corrected(_ lines: [OCRLine], in image: CGImage) -> [OCRLine] {
        guard isEnabled else { return lines }
        var result = lines
        for index in lines.indices {
            let next = index + 1 < lines.count ? lines[index + 1].text : nil
            if let text = correctedText(of: lines[index], nextLine: next, in: image) {
                result[index].text = text
            }
        }
        return result
    }

    /// The corrected text of `line`, or nil to keep Vision's.
    static func correctedText(of line: OCRLine, nextLine: String?, in image: CGImage) -> String? {
        let text = line.text
        guard let final = text.last, isUprightLeftToRight(line, in: image) else { return nil }

        if let visionMark = Mark(rawValue: final) {
            // A single mark after a word ("...", ".," and " ." are left
            // alone).
            guard let before = text.dropLast().last, Mark(rawValue: before) == nil, !before.isWhitespace,
                  let ink = inkEnding(of: line, in: image)
            else { return nil }
            guard let inkMark = ink.marks.first else {
                // Nothing after the last glyph: Vision's period isn't on
                // the page (when dropsPeriods is on: see there). Dropped
                // only mid-sentence (see the header),
                // and never a comma: at small sizes a comma can touch the
                // letter before it and vanish into it. Nor a period that
                // may have done so: the last glyph ends in a stub on the
                // baseline ("etc." in a bold face, the "c." one blob).
                // And not when the page shows a mark before thin strokes
                // Vision didn't read: the period is that mark ("Vol. I"
                // read as "Vol.").
                let continues = nextLine?.first?.isLowercase ?? false
                let markBeforeStrokes = ink.beforeStrokes == .mark && ink.strokeCount > 0
                return dropsPeriods && continues && visionMark == .period && !ink.lastGlyphEndsInStub
                    && !markBeforeStrokes ? String(text.dropLast()) : nil
            }
            // An unclear mark (nil) or more than one leaves the line alone.
            guard ink.marks.count == 1, let inkMark, inkMark != visionMark else { return nil }
            return String(text.dropLast()) + String(inkMark.rawValue)
        }

        // A run of thin strokes at the end: drop the one the page doesn't
        // show. The page's own run is counted back from its last glyph,
        // and must stop at something that can't be a stroke: a mark (the
        // hyphen in "4-2-7-1"), or a glyph clearly wider than one. Only
        // one: Vision adds a single stroke (all 17 on the two documents
        // whose words are images); a longer run the ink doesn't show is
        // letters the shape tests misjudge (in small capitals, "hill" was
        // read as "h" and three strokes).
        let claimed = Array(text.reversed().prefix { strokeCharacters.contains($0) })
        guard !claimed.isEmpty, claimed.count < text.count,
              let ink = inkEnding(of: line, in: image), ink.marks.isEmpty,
              ink.strokeCount == claimed.count - 1, let stopper = ink.beforeStrokes
        else { return nil }
        let excess = claimed.prefix(claimed.count - ink.strokeCount)
        switch stopper {
        case .mark:
            break
        case .glyph(let width, let height, let xHeights, let gapBefore):
            // Vision put the strokes after a space ("near |"), but the
            // page's last glyph is a word of its own: that word may be
            // what Vision read, in a shape the test below misjudges (a
            // handwritten "1" with a foot, in "Row 1").
            if text.dropLast(excess.count).last?.isWhitespace ?? false,
               gapBefore.map({ $0 >= wordSpaceMinimumWidth }) ?? true {
                return nil
            }
            if excess.allSatisfy({ $0 == "|" }) {
                // A "|" never touches a letter, so any glyph wider than a
                // stroke rules it out.
                guard width > strokeMaximumWidth else { return nil }
            } else {
                // An "l" or ")" is as tall as the line's tallest letters,
                // and might be merged with the letter before it: only a
                // glyph of one letter's width, clearly shorter than those,
                // rules them out ("tol": the last glyph is the "o"). Never
                // a "1": an old-style "1" is such a glyph. Never an "I":
                // a serif or monospace capital I is as wide as a letter,
                // and Roman numerals end lines ("Annex III", "Henry VIII").
                guard !excess.contains("1"), !excess.contains("I"),
                      width >= stopperMinimumWidth, width <= stopperMaximumWidth,
                      height <= shortGlyphMaximumHeight, xHeights <= shortGlyphMaximumXHeights
                else { return nil }
            }
        }
        let kept = String(text.dropLast(excess.count)).trimmingCharacters(in: .whitespaces)
        return kept.isEmpty ? nil : kept
    }

    /// The ink at the end of `line`, or nil when it can't be read one
    /// character per glyph: fewer glyphs than minimumGlyphsPerLetter for
    /// the letters and digits Vision read in the window (letters that
    /// touch).
    private static func inkEnding(of line: OCRLine, in image: CGImage) -> OCRInkEnding? {
        guard let ink = OCRInkEnding(of: line.box, in: image) else { return nil }
        let letters = CGFloat(line.text.filter { $0.isLetter || $0.isNumber }.count) * ink.windowShare
        return CGFloat(ink.glyphCount) >= minimumGlyphsPerLetter * letters ? ink : nil
    }

    /// Whether the line reads upright, left to right: its end is then at
    /// the right edge of its box. A crooked scan's lines tilt a few
    /// degrees; those fail the baseline test in OCRInkEnding anyway.
    private static func isUprightLeftToRight(_ line: OCRLine, in image: CGImage) -> Bool {
        guard let outline = line.outline, !OCRLayoutHelpers.isRightToLeft(line.text) else { return false }
        let dx = (outline.bottomRight.x - outline.bottomLeft.x) * CGFloat(image.width)
        let dy = (outline.bottomRight.y - outline.bottomLeft.y) * CGFloat(image.height)
        return dx > 0 && abs(dy) <= 0.05 * dx
    }

    /// A punctuation mark at the end of a line.
    enum Mark: Character {
        case period = ".", comma = ",", colon = ":", semicolon = ";"
    }
}

// MARK: - Reading the ink

/// What the ink shows at the end of one line.
nonisolated struct OCRInkEnding {
    /// The marks after the last glyph, left to right; nil for one that is
    /// neither a period, comma, colon nor semicolon (a quote, a stray
    /// blob). Empty when nothing follows the last glyph.
    var marks: [OCRLineEnds.Mark?]
    /// How many thin strokes the line ends with, counted back from its
    /// last glyph (only meaningful when `marks` is empty).
    var strokeCount: Int
    /// What comes before those strokes; nil when the window holds nothing
    /// else.
    var beforeStrokes: Stopper?
    /// How many glyphs the window shows, and the share of the line's box
    /// it covers (see OCRLineEnds.minimumGlyphsPerLetter).
    var glyphCount: Int
    var windowShare: CGFloat
    /// Whether the last glyph ends, on its right, in a stub that sits on
    /// the baseline and stays low: what a period touching the letter
    /// before it looks like (it can also be the foot of an "L" or a "t").
    /// Always false, not measured, while OCRLineEnds.dropsPeriods is off.
    var lastGlyphEndsInStub: Bool

    enum Stopper: Equatable {
        /// Something shorter than a letter: a hyphen, a dot.
        case mark
        /// A letter-sized glyph: its width and the gap between it and the
        /// ink before it (nil if none), in x-heights; its height as a
        /// fraction of the line's tall letters (`height`) and in x-heights
        /// (`xHeights`).
        case glyph(width: CGFloat, height: CGFloat, xHeights: CGFloat, gapBefore: CGFloat?)
    }

    /// Reads the end of the line in `box` (normalized, bottom-left
    /// origin, as OCRLine.box) from `image`; nil when the ink can't be
    /// read reliably.
    init?(of box: CGRect, in image: CGImage) {
        typealias T = OCRLineEnds
        // Pixel rows run top-down, boxes bottom-up.
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let lineTop = Int(((1 - box.maxY) * height).rounded()), lineBottom = Int(((1 - box.minY) * height).rounded())
        let lineHeight = CGFloat(lineBottom - lineTop)
        guard lineHeight >= 8 else { return nil }
        let left = max(box.minX * width, box.maxX * width - T.windowWidthInLineHeights * lineHeight)
        let right = min(width, box.maxX * width + T.rightReachInLineHeights * lineHeight)
        let margin = T.verticalMarginInLineHeights * lineHeight
        guard let patch = OCRInkPatch(image, pixelRect: CGRect(x: left, y: CGFloat(lineTop) - margin,
                                                               width: right - left,
                                                               height: lineHeight + 2 * margin))
        else { return nil }

        // The line's top and bottom rows inside the patch.
        let top = lineTop - patch.originY, bottom = lineBottom - patch.originY

        // Paper and ink levels from the line's own rows (none when the box
        // lies outside the image).
        let lineRows = max(0, top), lineRowsEnd = min(patch.height, bottom)
        guard lineRows < lineRowsEnd, let levels = patch.levels(rows: lineRows..<lineRowsEnd),
              levels.paper - levels.ink >= T.minimumContrast, levels.paper >= T.minimumPaperLevel
        else { return nil }

        // This line's blobs. Those reaching the window's top or bottom
        // edge belong to the lines around it (cut, below).
        let threshold = (levels.paper + levels.ink) / 2
        let inLine = patch.blobs(darkerThan: threshold, minimumPixels: T.minimumBlobPixels)
            .filter { $0.maxY > top && $0.minY < bottom }
        let blobs = inLine.filter { $0.minY > 0 && $0.maxY < patch.height }
        // One edge only: what crosses both is a rule or a box border.
        let cut = inLine.filter { ($0.minY == 0) != ($0.maxY == patch.height) }
        let letterHeights = blobs.map(\.height).filter { CGFloat($0) >= T.letterMinimumHeightInLineHeights * lineHeight }
        guard letterHeights.count >= 3 else { return nil }
        let xHeight = CGFloat(letterHeights.sorted()[Int(Double(letterHeights.count) * T.xHeightPercentile)])
        guard xHeight >= T.minimumXHeight else { return nil }

        // Printed text only: glyphs on one baseline, standing apart (see
        // minimumOnBaselineFraction and maximumOverlappingFraction).
        let letters = blobs.filter { CGFloat($0.height) >= T.glyphMinimumHeight * xHeight }.sorted { $0.minX < $1.minX }
        guard letters.count >= T.minimumGlyphs else { return nil }
        let tallHeights = letters.map(\.height).filter { CGFloat($0) >= T.tallGlyphMinimumHeight * xHeight }.sorted()
        let tallHeight = tallHeights.isEmpty ? xHeight : CGFloat(tallHeights[tallHeights.count / 2])
        let bottoms = letters.map(\.maxY)
        let tolerance = max(1, Int(0.1 * xHeight))
        let baseline = Self.densestValue(bottoms, tolerance: tolerance)
        let onBaseline = bottoms.filter { abs($0 - baseline) <= tolerance }.count
        let overlapping = zip(letters, letters.dropFirst()).filter { left, right in
            min(left.maxX, right.maxX) - max(left.minX, right.minX) > max(1, Int(0.05 * xHeight))
        }.count
        guard Double(onBaseline) >= T.minimumOnBaselineFraction * Double(bottoms.count),
              Double(overlapping) <= T.maximumOverlappingFraction * Double(letters.count - 1)
        else { return nil }

        // The ink as columns, one per character (see OCRInkColumn), from
        // this line's blobs only: nothing of a line starts below its
        // baseline, so a blob that does is the next line's (an "i"'s dot,
        // or a whole letter when lines are set close), which would pass
        // for a mark or a glyph at the end of this one.
        let ownBlobs = blobs.filter { $0.minY < baseline }
        let columns = OCRInkColumn.columns(of: ownBlobs, baseline: CGFloat(baseline), xHeight: xHeight)
        // A glyph column holds a letter-sized blob; a colon's two dots
        // span the x-height together, but are still a mark.
        let isGlyph = { (column: OCRInkColumn) in
            column.blobs.contains { CGFloat($0.height) >= T.glyphMinimumHeight * xHeight }
        }
        guard let lastGlyphIndex = columns.lastIndex(where: isGlyph),
              CGFloat(columns[lastGlyphIndex].box.height) <= T.maximumGlyphHeight * xHeight
        else { return nil }
        glyphCount = columns.filter(isGlyph).count
        windowShare = min(1, (box.maxX * width - left) / max(1, box.width * width))

        // The end of the line must be in plain sight: not run into the
        // line above or below (an ascender touching a descender makes
        // one blob the window's edge cuts, and its letters vanish from
        // the line: "week" read as "wee"), nor past the window's right
        // edge (Vision's box ended before the line did).
        let lastGlyph = columns[lastGlyphIndex].box
        guard !cut.contains(where: { $0.maxX > lastGlyph.maxX }), columns[columns.count - 1].box.maxX < patch.width
        else { return nil }

        // Marks after the last glyph.
        let trailing = columns[(lastGlyphIndex + 1)...]
        if let first = trailing.first, CGFloat(first.box.minX - lastGlyph.maxX) > T.maximumMarkGap * xHeight {
            return nil
        }
        marks = trailing.map { $0.mark(baseline: CGFloat(baseline), xHeight: xHeight) }

        // A stub at the last glyph's right end: the pixel columns at its
        // right edge whose ink reaches the baseline and stays low, at
        // least a period's width, and somewhere a period's height (a
        // serif's foot is thinner). Only the period drop asks, so not
        // measured while that is off.
        var stubWidth = 0, stubHeight = 0
        if T.dropsPeriods {
            for x in (lastGlyph.minX..<lastGlyph.maxX).reversed() {
                guard let ink = patch.darkRows(inColumn: x, rows: lastGlyph.minY..<lastGlyph.maxY,
                                               threshold: threshold),
                      CGFloat(ink.lowerBound) >= CGFloat(baseline) - T.stubMaximumHeight * xHeight,
                      abs(ink.upperBound - baseline) <= tolerance
                else { break }
                stubWidth += 1
                stubHeight = max(stubHeight, ink.count)
            }
        }
        lastGlyphEndsInStub = CGFloat(stubWidth) >= T.stubMinimumSize * xHeight
            && CGFloat(stubHeight) >= T.stubMinimumSize * xHeight

        // Thin strokes back from the last glyph, and what stops them. A
        // small mark above the x-height (the dot of an "i" that didn't
        // join its stem, an accent) is neither.
        var strokes = 0
        var stopper: Stopper?
        for index in columns[...lastGlyphIndex].indices.reversed() {
            let column = columns[index]
            if isGlyph(column) {
                let width = CGFloat(column.box.width) / xHeight
                if width <= T.strokeMaximumWidth {
                    strokes += 1
                    continue
                }
                let gap = index > 0 ? CGFloat(column.box.minX - columns[index - 1].box.maxX) / xHeight : nil
                stopper = .glyph(width: width, height: CGFloat(column.box.height) / tallHeight,
                                 xHeights: CGFloat(column.box.height) / xHeight, gapBefore: gap)
            } else if column.isLow(baseline: CGFloat(baseline), xHeight: xHeight) {
                stopper = .mark
            } else {
                continue
            }
            break
        }
        strokeCount = strokes
        beforeStrokes = stopper
    }

    /// The value with the most others within `tolerance` of it; ties go
    /// to the smaller value.
    private static func densestValue(_ values: [Int], tolerance: Int) -> Int {
        var best = values[0], bestCount = -1
        for value in values.sorted() {
            let count = values.filter { abs($0 - value) <= tolerance }.count
            if count > bestCount { best = value; bestCount = count }
        }
        return best
    }
}

/// Blobs that share their horizontal extent: one character's ink (an "i"
/// and its dot, a colon's two dots, an accented letter).
nonisolated struct OCRInkColumn {
    var box: OCRInkBlob
    /// Top to bottom.
    var blobs: [OCRInkBlob]

    /// Two blobs belong to one column when they overlap horizontally by at
    /// least half the narrower one's width, except that a small low blob
    /// (a period, a comma, a hyphen) never joins a letter: a period
    /// tucked under the arm of a "T" or an "r" stays its own column.
    static func columns(of blobs: [OCRInkBlob], baseline: CGFloat, xHeight: CGFloat) -> [OCRInkColumn] {
        // Letters, low marks, and everything else (high dots, accents).
        func kind(_ blob: OCRInkBlob) -> Int {
            if CGFloat(blob.height) >= OCRLineEnds.glyphMinimumHeight * xHeight { return 0 }
            return isLow(blob, baseline: baseline, xHeight: xHeight) ? 1 : 2
        }
        var columns: [OCRInkColumn] = []
        for blob in blobs.sorted(by: { ($0.minX, $0.minY) < ($1.minX, $1.minY) }) {
            if var last = columns.last {
                let overlap = min(last.box.maxX, blob.maxX) - max(last.box.minX, blob.minX)
                let kinds = Set(last.blobs.map(kind) + [kind(blob)])
                if 2 * overlap >= min(last.box.width, blob.width) && !kinds.isSuperset(of: [0, 1]) {
                    last.box = OCRInkBlob(minX: min(last.box.minX, blob.minX), maxX: max(last.box.maxX, blob.maxX),
                                          minY: min(last.box.minY, blob.minY), maxY: max(last.box.maxY, blob.maxY),
                                          pixelCount: last.box.pixelCount + blob.pixelCount)
                    last.blobs = (last.blobs + [blob]).sorted { $0.minY < $1.minY }
                    columns[columns.count - 1] = last
                    continue
                }
            }
            columns.append(OCRInkColumn(box: blob, blobs: [blob]))
        }
        return columns
    }

    /// Whether a blob reaches into the lower part of the x-height band
    /// (a period, a comma, a hyphen), rather than sitting above it (the
    /// dot of an "i", an accent, a quote).
    static func isLow(_ blob: OCRInkBlob, baseline: CGFloat, xHeight: CGFloat) -> Bool {
        CGFloat(blob.maxY) > baseline - 0.4 * xHeight
    }

    func isLow(baseline: CGFloat, xHeight: CGFloat) -> Bool {
        Self.isLow(box, baseline: baseline, xHeight: xHeight)
    }

    /// The punctuation mark this column is, if any: one dot or comma, or
    /// a high dot over a dot (colon) or over a comma (semicolon).
    func mark(baseline: CGFloat, xHeight: CGFloat) -> OCRLineEnds.Mark? {
        let shapes = blobs.map { Self.shape(of: $0, baseline: baseline, xHeight: xHeight) }
        switch shapes {
        case [.dot]: return .period
        case [.comma]: return .comma
        case [.high, .dot]: return .colon
        case [.high, .comma]: return .semicolon
        default: return nil
        }
    }

    private enum Shape { case dot, comma, high, other }

    /// A period is a small dot on the baseline; a comma is about twice as
    /// tall and hangs below it (measured at 216 dpi: periods 3 px square,
    /// no descent; commas 3-4 px wide, 6-7 px tall, 0.12-0.22 x-heights
    /// below the baseline). A high dot sits in the upper half of the
    /// x-height: the top of a colon or semicolon.
    private static func shape(of blob: OCRInkBlob, baseline: CGFloat, xHeight: CGFloat) -> Shape {
        let width = CGFloat(blob.width), height = CGFloat(blob.height)
        let descent = (CGFloat(blob.maxY) - baseline) / xHeight
        if width > 0.45 * xHeight { return .other }
        if CGFloat(blob.maxY) <= baseline - 0.4 * xHeight {
            return width <= 0.3 * xHeight && height <= 0.35 * xHeight ? .high : .other
        }
        if width <= 0.3 * xHeight && height <= 0.3 * xHeight && abs(descent) <= 0.12 { return .dot }
        if width <= 0.35 * xHeight && height >= 0.28 * xHeight && height <= 0.75 * xHeight
            && descent > 0.08 && descent <= 0.5 && CGFloat(blob.minY) >= baseline - 0.4 * xHeight {
            return .comma
        }
        return .other
    }
}

// MARK: - Pixels

/// A connected blob of dark pixels; max edges are exclusive. Coordinates
/// are relative to the patch, rows top-down.
nonisolated struct OCRInkBlob: Sendable, Equatable {
    var minX: Int, maxX: Int, minY: Int, maxY: Int
    var pixelCount: Int
    var width: Int { maxX - minX }
    var height: Int { maxY - minY }
}

/// An 8-bit grey copy of one rectangle of the page render.
nonisolated struct OCRInkPatch {
    let width: Int
    let height: Int
    /// The patch's top-left corner in the page image, in pixels.
    let originX: Int
    let originY: Int
    private let pixels: [UInt8]

    /// Copies `pixelRect` (top-left origin, in pixels) of `image` into
    /// grey. The OCR render is already grey; any other image is converted
    /// by Core Graphics.
    init?(_ image: CGImage, pixelRect: CGRect) {
        let rect = pixelRect.integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !rect.isEmpty, let crop = image.cropping(to: rect) else { return nil }
        let width = crop.width, height = crop.height
        var pixels = [UInt8](repeating: 255, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.width = width
        self.height = height
        self.originX = Int(rect.minX)
        self.originY = Int(rect.minY)
        self.pixels = pixels
    }

    /// The paper (90th percentile) and ink (1st percentile) grey levels of
    /// the given rows. Nil for an empty range.
    func levels(rows: Range<Int>) -> (paper: Int, ink: Int)? {
        guard !rows.isEmpty, width > 0 else { return nil }
        var histogram = [Int](repeating: 0, count: 256)
        for y in rows {
            for x in 0..<width { histogram[Int(pixels[y * width + x])] += 1 }
        }
        let total = rows.count * width
        func percentile(_ fraction: Double) -> Int {
            let target = Int(Double(total) * fraction)
            var seen = 0
            for level in 0..<256 {
                seen += histogram[level]
                if seen > target { return level }
            }
            return 255
        }
        return (percentile(0.9), percentile(0.01))
    }

    /// The rows from the first to the last pixel at or below `threshold`
    /// in pixel column `x`, within `rows`; nil when there is none.
    func darkRows(inColumn x: Int, rows: Range<Int>, threshold: Int) -> Range<Int>? {
        guard x >= 0, x < width else { return nil }
        let rows = rows.clamped(to: 0..<height)
        guard let first = rows.first(where: { Int(pixels[$0 * width + x]) <= threshold }),
              let last = rows.last(where: { Int(pixels[$0 * width + x]) <= threshold })
        else { return nil }
        return first..<(last + 1)
    }

    /// The 8-connected blobs of pixels at or below `threshold`, with at
    /// least `minimumPixels` pixels.
    func blobs(darkerThan threshold: Int, minimumPixels: Int) -> [OCRInkBlob] {
        var visited = [Bool](repeating: false, count: width * height)
        var result: [OCRInkBlob] = []
        var stack: [Int] = []
        for start in 0..<(width * height) where !visited[start] && Int(pixels[start]) <= threshold {
            visited[start] = true
            stack.append(start)
            var blob = OCRInkBlob(minX: width, maxX: 0, minY: height, maxY: 0, pixelCount: 0)
            while let index = stack.popLast() {
                let x = index % width, y = index / width
                blob.minX = min(blob.minX, x); blob.maxX = max(blob.maxX, x + 1)
                blob.minY = min(blob.minY, y); blob.maxY = max(blob.maxY, y + 1)
                blob.pixelCount += 1
                for dy in -1...1 {
                    for dx in -1...1 where dx != 0 || dy != 0 {
                        let nx = x + dx, ny = y + dy
                        guard nx >= 0, nx < width, ny >= 0, ny < height else { continue }
                        let neighbour = ny * width + nx
                        if !visited[neighbour] && Int(pixels[neighbour]) <= threshold {
                            visited[neighbour] = true
                            stack.append(neighbour)
                        }
                    }
                }
            }
            if blob.pixelCount >= minimumPixels { result.append(blob) }
        }
        return result
    }
}
