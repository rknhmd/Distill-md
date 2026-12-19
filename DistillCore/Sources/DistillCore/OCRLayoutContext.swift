//
//  OCRLayoutContext.swift
//  DistillCore
//
//  Facts about the whole document that the OCR layout pass needs before
//  it can lay out any single page: how tall a body line is, which lines
//  are page furniture (page numbers, running headers and footers,
//  watermarks), how far apart paragraphs are, and which hyphenated words
//  are really one word broken at a line end.
//
//  Built once, after every page has been OCR'd, from all OCR'd pages of
//  the document (not only one run of consecutive pages): a running
//  footer is recognised by repeating across pages.
//
//  Tables (stage 2's .table blocks) are left out of the geometry and the
//  furniture statistics, since their cells are laid out by Vision, not
//  by these rules. Their words still count as vocabulary.
//

import Foundation
import CoreGraphics
import NaturalLanguage

nonisolated struct OCRDocumentContext: Sendable {

    // MARK: - Thresholds

    /// Lines of at least this many characters define the body text's
    /// size. Shorter lines are mostly headings, labels and numbers.
    static let minimumBodyLineLength = 20

    /// The header and footer bands: the top and bottom 8% of the page.
    /// Measured on the failing document: every page number and running
    /// line sat inside 8%, and no body line did.
    static let marginBandFraction: CGFloat = 0.08

    /// A margin-band line is furniture only if it stands at least one
    /// body-line height clear of every line outside the band. Without
    /// this, a table or paragraph that runs into the band would lose
    /// numeric cells that look like page numbers.
    static let marginIsolationInBodyLines: CGFloat = 1

    /// Running headers and footers must repeat on at least this many
    /// pages, and on at least half of them, and only documents with at
    /// least this many OCR'd pages are checked: on a 2-page document
    /// "repeats on every page" is too weak a signal.
    static let minimumRunningHeaderPages = 3
    static let runningHeaderPageFraction = 0.5

    /// The page-number offset (printed number minus physical page) needs
    /// this many pages agreeing, unless it is 0. Measured: the failing
    /// document's front matter prints "1" on physical page 2, so the
    /// offset is -1, and a single stray number must not set it.
    static let minimumPageNumberVotes = 2

    /// A diagonally rotated line (OCRBox.isRotatedDiagonally) taller than
    /// this share of the page is a watermark, even if it appears on one
    /// page only (measured: the failing document's 482 pt "Public
    /// Consultation" box on page 2). Sideways text never counts: it is
    /// as tall as it is long.
    static let watermarkMinimumHeightFraction: CGFloat = 0.25
    /// Smaller diagonal text is a watermark when it repeats on this many
    /// pages.
    static let watermarkMinimumPages = 2
    /// A slanted line (OCRBox.isSlanted) whose letters are at least this
    /// many body-line heights tall (OCRBox.glyphHeight) is a watermark.
    /// Vision often reads only a fragment of a watermark ("SP", "lublic"):
    /// too short for the height rule, too square for isRotated, and
    /// different on every page. Measured over 6,460 Vision lines (the
    /// failing document, the 13-document regression set forced through
    /// OCR, the harness fixtures): all 9 watermark lines slant 44.7-45.3°
    /// with letters 3.8-7.8x body height; the 7 other lines slanting 10°
    /// or more (sideways labels, diagram and handwriting debris) have
    /// letters at most 1.2x body height.
    static let watermarkMinimumGlyphHeightInBodyLines: CGFloat = 2.5
    /// A watermark is stamped at the same place on every page, so a line
    /// that doesn't run upright, with display-size letters nearly as tall
    /// as a watermark's (its ink is the watermark's letters), lying inside
    /// the box of that watermark as found on another page (this share of
    /// its area or more), is a scrap of it, whatever Vision read and
    /// however it turned it. Measured on the 66-page document whose words
    /// are images: Vision read the first two letters of its diagonal
    /// watermark on one page sideways (90°, so not slanted) as a Cyrillic
    /// letter and a digit, letters 6.5x body height and 0.92x those of the
    /// watermark word found whole on 5 other pages, wholly inside its box;
    /// the watermark's own words on its blank page, 1.0x. With half as
    /// tall, sideways display words set across the band in two thirds of
    /// the watermark's letter size were dropped too.
    /// Upright display-size text (a cover title under a watermark) is
    /// never a scrap. Nor is sideways text away from the watermark's own
    /// band: a diagonal watermark's upright box covers most of the page,
    /// so a scrap's centre must also lie within this many of the
    /// watermark's letter heights of its centre line. Measured: the
    /// scraps on that document lie 0.01-0.1 letter heights from it; a
    /// sideways section title in the margin of a synthetic page under a
    /// diagonal watermark, 1.2 and more.
    /// And a scrap lies along the band, not across it: both ends of its
    /// own centre line lie within the second distance of the watermark's
    /// (its ink is the watermark's, whose letters stand within half a
    /// letter height of that line). Measured: the scrap's ends lie 0.23-
    /// 0.47 letter heights from it; a 48 pt title set sideways up the
    /// middle of a synthetic page under a diagonal watermark, its centre
    /// 0.24 from the line, reaches 0.98-1.47 at its ends.
    static let watermarkScrapMinimumOverlap: CGFloat = 0.8
    static let watermarkScrapMinimumGlyphRatio: CGFloat = 0.8
    static let watermarkScrapMaximumDistance: CGFloat = 0.5
    static let watermarkScrapMaximumEndDistance: CGFloat = 0.6

    /// Two lines are a paragraph break when their centres are more than
    /// this many body-line heights apart. Measured on the failing
    /// document (body line 11.55 pt): lines within a paragraph are at
    /// most 1.73 apart (202 pairs); paragraph breaks are at least 2.07,
    /// except numbered question items at 1.64-1.79, which their markers
    /// catch instead.
    static let defaultParagraphPitch: CGFloat = 1.95

    /// Double- or 1.5-spaced documents: the paragraph pitch is raised to
    /// this multiple of the typical pitch between wrapped lines.
    /// Measured on a double-spaced variant (wrapped lines about 2.2
    /// apart): with the fixed 1.95, every line became its own paragraph.
    static let wrappedPitchHeadroom: CGFloat = 1.25
    /// ...but only with at least this many certainly-wrapped line pairs
    /// to judge from.
    static let minimumWrappedPairs = 5

    /// The hyphenation lexicon's language is voted on by up to this many
    /// lines of at least minimumBodyLineLength characters, taken evenly
    /// from the whole document, each judged on its own.
    /// NLLanguageRecognizer judges a string by its opening words (measured:
    /// one French sentence followed by 16 English ones reads as French
    /// with probability 1.0), so the earlier single sample of the first
    /// 400 lines was decided by the document's first line or two. On a
    /// 66-page English consultation whose words are images, those came
    /// from its version table and read as French, so the English lexicon
    /// was never used; the vote reads it as English. 40 lines take about
    /// 25 ms (one recogniser call each), and only a document with a
    /// line-end hyphen to judge runs the vote; 200 lines gave the same
    /// answer on the documents measured.
    static let languageSampleLines = 40

    // MARK: - Facts

    /// Median height of a body line, in points.
    var bodyHeight: CGFloat = 10
    /// Median width of one character of body text, in points.
    var charWidth: CGFloat = 5
    /// Printed page number minus physical page number, when the
    /// document's page numbers agree on one. Nil: no page numbers found.
    var pageNumberOffset: Int?
    /// Furniture keys (see furnitureKey) of running headers and footers.
    var runningHeaderKeys: Set<String> = []
    /// Furniture keys of diagonal text repeated across pages.
    var watermarkKeys: Set<String> = []
    /// Every watermark line found by its shape (isWatermarkByShape), and
    /// where it sits (see watermarkScrapMinimumOverlap).
    var watermarkFootprints: [OCRWatermarkFootprint] = []
    /// Every word (lowercased, hyphens kept) and how often it appears.
    var vocabulary: [String: Int] = [:]
    /// Words formed by joining a line-end hyphenation ("regu-" +
    /// "lations") that the document language's lexicon knows.
    var lexiconWords: Set<String> = []
    /// Paragraph-break threshold in body-line heights (see
    /// defaultParagraphPitch).
    var paragraphPitch: CGFloat = defaultParagraphPitch
    /// Which clause numbers head a section, and misread numbers put right.
    var outline = OCRDocumentOutline()

    // MARK: - Building

    static func build(from pages: [OCRLayoutPage]) -> OCRDocumentContext {
        var context = OCRDocumentContext()

        // Each page's plain lines, in order, as runs (one per .lines
        // block, so a pair of "consecutive" lines never straddles a table).
        let runsByPage: [[[OCRBox]]] = pages.map { page in
            lineRuns(of: page).map { run in
                run.map { OCRBox($0, pageNumber: page.number, pageSize: page.size) }.filter { !$0.text.isEmpty }
            }
        }
        let linesByPage = runsByPage.map { $0.flatMap { $0 } }
        let allLines = linesByPage.flatMap { $0 }
        context.outline = OCRDocumentOutline.build(allLines.map { ($0.page, $0.text) })

        // Body size: the median of long, upright lines.
        let body = allLines.filter { $0.text.count >= minimumBodyLineLength && !$0.isRotated }
        context.bodyHeight = OCRLayoutHelpers.median(body.map(\.height))
            ?? OCRLayoutHelpers.median(allLines.map(\.height)) ?? 10
        context.charWidth = OCRLayoutHelpers.median(body.map { $0.width / CGFloat($0.text.count) })
            ?? context.bodyHeight * 0.5

        // The lines in each page's header/footer bands that stand clear
        // of the body: the only lines that can be page numbers or
        // running headers.
        let marginLines: [[OCRBox]] = zip(pages, linesByPage).map { page, lines in
            let isolated = isolatedMarginLines(lines, tableLines: tableLines(of: page),
                                               pageHeight: page.size.height, bodyHeight: context.bodyHeight)
            return lines.indices.filter { isolated.contains($0) }.map { lines[$0] }
        }

        context.pageNumberOffset = votedPageNumberOffset(pages: pages, marginLines: marginLines)
        if pages.count >= minimumRunningHeaderPages {
            context.runningHeaderKeys = repeatedKeys(pages: pages, marginLines: marginLines)
        }

        // Watermarks: diagonal text repeated on several pages. (One huge
        // diagonal is caught per page in isFurniture.) Sideways lines
        // don't vote: a sideways table's header repeats on every page
        // the table runs over.
        var rotatedPages: [String: Set<Int>] = [:]
        for line in allLines where line.isRotatedDiagonally {
            rotatedPages[furnitureKey(line.text), default: []].insert(line.page)
        }
        context.watermarkKeys = Set(rotatedPages.filter { $0.value.count >= watermarkMinimumPages }.keys)
        for (page, lines) in zip(pages, linesByPage) {
            for line in lines where context.isWatermarkByShape(line, pageHeight: page.size.height) {
                guard let glyphHeight = line.glyphHeight, let angle = line.angle else { continue }   // no outline
                context.watermarkFootprints.append(OCRWatermarkFootprint(
                    page: page.number, pageSize: page.size,
                    box: CGRect(x: line.x0, y: line.top, width: line.width, height: line.height),
                    glyphHeight: glyphHeight, angle: angle))
            }
        }

        // Dehyphenation evidence: the document's own words (tables
        // included), plus the language lexicon's verdict on each joined
        // candidate.
        let tableText = pages.flatMap { tableLines(of: $0) }.map(\.text)
        for text in allLines.map(\.text) + tableText {
            for word in text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "-" }) where word.count >= 2 {
                context.vocabulary[String(word), default: 0] += 1
            }
        }
        context.lexiconWords = lexiconWords(candidates: hyphenationCandidates(runsByPage),
                                            lines: allLines.map(\.text))

        if let pitch = wrappedLinePitch(runsByPage, bodyHeight: context.bodyHeight) {
            context.paragraphPitch = max(defaultParagraphPitch, wrappedPitchHeadroom * pitch)
        }
        return context
    }

    /// The page's plain lines, one array per .lines block.
    static func lineRuns(of page: OCRLayoutPage) -> [[OCRLine]] {
        page.blocks.compactMap { block in
            if case .lines(let lines) = block { return lines }
            return nil
        }
    }

    /// The lines stage 2 placed inside tables, in page points.
    static func tableLines(of page: OCRLayoutPage) -> [OCRBox] {
        page.blocks.flatMap { block -> [OCRBox] in
            guard case .table(_, _, let lines) = block else { return [] }
            return lines.map { OCRBox($0, pageNumber: page.number, pageSize: page.size) }
        }
    }

    // MARK: - Furniture

    static func isInMarginBand(_ line: OCRBox, pageHeight: CGFloat) -> Bool {
        line.top < marginBandFraction * pageHeight || line.bottom > (1 - marginBandFraction) * pageHeight
    }

    /// Indices of `lines` that sit in the header/footer band AND stand
    /// at least one body-line height clear, vertically, of every line
    /// outside the band, table cells included.
    ///
    /// With `chained`, a band line close to the body joins it, and so
    /// does a band line close to THAT line, so a paragraph that runs two
    /// lines into the footer band is body text all the way down. The
    /// join ladder uses the chained version (measured on the IEEE paper
    /// forced through OCR: unchained, a column's last line 13 pt into
    /// the band counted as isolated and lost its join into the next
    /// column). Furniture removal uses the plain one: chained, slide
    /// footers set close to the slide's text stopped being removed on 2
    /// of the 76 slides of a lecture deck.
    static func isolatedMarginLines(_ lines: [OCRBox], tableLines: [OCRBox], pageHeight: CGFloat,
                                    bodyHeight: CGFloat, chained: Bool = false) -> Set<Int> {
        let clearance = marginIsolationInBodyLines * bodyHeight
        // Whether the vertical gap between two boxes (negative if they
        // overlap) is under the clearance.
        func isNear(_ a: OCRBox, _ b: OCRBox) -> Bool { max(a.top - b.bottom, b.top - a.bottom) < clearance }

        var body = (lines + tableLines).filter { !isInMarginBand($0, pageHeight: pageHeight) }
        let band = lines.indices.filter { isInMarginBand(lines[$0], pageHeight: pageHeight) }
        var isolated = Set(band.filter { index in !body.contains { isNear($0, lines[index]) } })
        guard chained else { return isolated }

        // Chained: band lines next to the body are body too; repeat until
        // no more band lines touch it (a few rounds: band lines are few).
        body += band.filter { !isolated.contains($0) }.map { lines[$0] }
        var grew = true
        while grew {
            grew = false
            for index in isolated where body.contains(where: { isNear($0, lines[index]) }) {
                isolated.remove(index)
                body.append(lines[index])
                grew = true
            }
        }
        return isolated
    }

    /// Whether `line` is page furniture to drop. `isIsolatedMarginLine`
    /// comes from isolatedMarginLines; only those lines can be page
    /// numbers or running headers, so a number in mid-page is never
    /// touched.
    func isFurniture(_ line: OCRBox, pageSize: CGSize, isIsolatedMarginLine: Bool) -> Bool {
        if isWatermarkByShape(line, pageHeight: pageSize.height) || isWatermarkScrap(line, pageSize: pageSize) {
            return true
        }
        guard isIsolatedMarginLine else { return false }
        if let offset = pageNumberOffset, let value = Self.pageNumberValue(line.text), value - line.page == offset {
            return true
        }
        return runningHeaderKeys.contains(Self.furnitureKey(line.text))
    }

    /// A watermark recognised by its own shape: a huge or repeated
    /// diagonal line, or a slanted one with display-size letters.
    func isWatermarkByShape(_ line: OCRBox, pageHeight: CGFloat) -> Bool {
        if line.isRotatedDiagonally
            && (line.height >= Self.watermarkMinimumHeightFraction * pageHeight
                || watermarkKeys.contains(Self.furnitureKey(line.text))) {
            return true
        }
        return line.isSlanted && hasDisplaySizeLetters(line)
    }

    /// A piece of a watermark that another page shows by its shape (see
    /// watermarkScrapMinimumOverlap): inside its box and on its band.
    /// Only lines with an outline qualify: it gives both the angle and
    /// the letter size.
    func isWatermarkScrap(_ line: OCRBox, pageSize: CGSize) -> Bool {
        guard hasDisplaySizeLetters(line), let glyphHeight = line.glyphHeight,
              let angle = line.angle, abs(angle) >= OCRBox.minimumRotationDegrees,
              line.width > 0, line.height > 0 else { return false }
        let box = CGRect(x: line.x0, y: line.top, width: line.width, height: line.height)
        // The ends of the line's centre line: its upright box holds the
        // line's length along its angle and its letters' height across.
        let radians = angle * .pi / 180
        let sine = abs(sin(radians)), cosine = abs(cos(radians))
        let length = max(0, sine >= cosine ? (line.height - glyphHeight * cosine) / sine
                                           : (line.width - glyphHeight * sine) / cosine)
        let ends = [-0.5, 0.5].map { (side: CGFloat) in
            CGPoint(x: box.midX + side * length * cos(radians), y: box.midY - side * length * sin(radians))
        }
        return watermarkFootprints.contains { footprint in
            guard footprint.page != line.page,
                  abs(footprint.pageSize.width - pageSize.width) <= 1,
                  abs(footprint.pageSize.height - pageSize.height) <= 1,
                  glyphHeight >= Self.watermarkScrapMinimumGlyphRatio * footprint.glyphHeight else { return false }
            let overlap = footprint.box.intersection(box)
            return !overlap.isNull
                && overlap.width * overlap.height >= Self.watermarkScrapMinimumOverlap * box.width * box.height
                && footprint.distanceFromCentreLine(CGPoint(x: box.midX, y: box.midY))
                    <= Self.watermarkScrapMaximumDistance * footprint.glyphHeight
                && ends.allSatisfy {
                    footprint.distanceFromCentreLine($0) <= Self.watermarkScrapMaximumEndDistance * footprint.glyphHeight
                }
        }
    }

    /// Letters at least watermarkMinimumGlyphHeightInBodyLines tall.
    private func hasDisplaySizeLetters(_ line: OCRBox) -> Bool {
        line.glyphHeight.map { $0 >= Self.watermarkMinimumGlyphHeightInBodyLines * bodyHeight } ?? false
    }

    /// The number a page-number line prints: "12", "(12)", "- 12 -",
    /// "Page 12 of 40", "12 / 40", or a circled number "⑫".
    ///
    /// Circled numbers, fullwidth digits and fullwidth brackets count as
    /// the ASCII they stand for, so a number printed in a circle that
    /// Vision read part circled, part plain is still recognised.
    /// Measured on the 66-page document whose words are images: one
    /// page's circled two-digit number came out as a circled digit, a
    /// plain digit and a fullwidth ")", and stayed in the text.
    static func pageNumberValue(_ text: String) -> Int? {
        var plain = ""
        for scalar in text.trimmingCharacters(in: .whitespaces).unicodeScalars {
            switch scalar.value {
            case 0x2460...0x2473: plain += String(scalar.value - 0x2460 + 1)     // ① ... ⑳
            case 0x3251...0x325F: plain += String(scalar.value - 0x3251 + 21)    // ㉑ ... ㉟
            case 0x32B1...0x32BF: plain += String(scalar.value - 0x32B1 + 36)    // ㊱ ... ㊿
            case 0xFF10...0xFF19: plain += String(scalar.value - 0xFF10)         // ０ ... ９
            case 0xFF08: plain += "("
            case 0xFF09: plain += ")"
            default: plain.unicodeScalars.append(scalar)
            }
        }
        guard let match = OCRLayoutPatterns.pageNumber.firstMatch(in: plain),
              let number = Range(match.range(at: 1), in: plain) else { return nil }
        return Int(plain[number])
    }

    /// Lowercased text with digit runs replaced by "#" and spaces
    /// collapsed, so "Page 3 of 9" and "Page 4 of 9" share one key.
    static func furnitureKey(_ text: String) -> String {
        let lower = text.lowercased()
        return OCRLayoutPatterns.digits
            .stringByReplacingMatches(in: lower, range: NSRange(lower.startIndex..., in: lower), withTemplate: "#")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The offset most margin-band page numbers agree on. Accepted with
    /// minimumPageNumberVotes pages, or a single vote for offset 0 (the
    /// printed number is the physical page). Ties go to the offset
    /// closest to 0, so the result doesn't depend on dictionary order.
    private static func votedPageNumberOffset(pages: [OCRLayoutPage], marginLines: [[OCRBox]]) -> Int? {
        var votes: [Int: Int] = [:]
        for (page, lines) in zip(pages, marginLines) {
            for line in lines {
                if let value = pageNumberValue(line.text) { votes[value - page.number, default: 0] += 1 }
            }
        }
        let best = votes.sorted { a, b in
            a.value != b.value ? a.value > b.value : (abs(a.key) != abs(b.key) ? abs(a.key) < abs(b.key) : a.key < b.key)
        }.first
        guard let best, best.value >= minimumPageNumberVotes || best.key == 0 else { return nil }
        return best.key
    }

    /// Furniture keys found in the margin band of at least
    /// max(3, half of the OCR'd pages).
    private static func repeatedKeys(pages: [OCRLayoutPage], marginLines: [[OCRBox]]) -> Set<String> {
        var pagesByKey: [String: Set<Int>] = [:]
        for (page, lines) in zip(pages, marginLines) {
            for line in lines { pagesByKey[furnitureKey(line.text), default: []].insert(page.number) }
        }
        let needed = max(minimumRunningHeaderPages,
                         Int((Double(pages.count) * runningHeaderPageFraction).rounded(.up)))
        return Set(pagesByKey.filter { !$0.key.isEmpty && $0.value.count >= needed }.keys)
    }

    // MARK: - Hyphenation

    /// ("regu", "lations") for a line ending "...regu-" followed by one
    /// starting "lations...": the broken word's two halves.
    static func hyphenatedParts(_ left: String, _ right: String) -> (left: String, right: String)? {
        guard let ending = OCRLayoutPatterns.hyphenatedEnding.firstMatch(in: left),
              let leftRange = Range(ending.range(at: 1), in: left),
              let start = OCRLayoutPatterns.lowercaseRun.prefixMatch(in: right),
              let rightRange = Range(start.range, in: right) else { return nil }
        return (String(left[leftRange]), String(right[rightRange]))
    }

    /// Every joined word ("regulations") a consecutive line pair could
    /// form.
    private static func hyphenationCandidates(_ runsByPage: [[[OCRBox]]]) -> Set<String> {
        var candidates: Set<String> = []
        for run in runsByPage.joined() {
            for (a, b) in zip(run, run.dropFirst()) {
                if let parts = hyphenatedParts(a.text, b.text) { candidates.insert((parts.left + parts.right).lowercased()) }
            }
        }
        return candidates
    }

    /// The candidates the document language's word list contains.
    /// NLEmbedding's English vocabulary has 57,171 words and loads in
    /// about 10 ms (measured); languages without an embedding get no
    /// lexicon, which keeps every hyphen (the safe default).
    private static func lexiconWords(candidates: Set<String>, lines: [String]) -> Set<String> {
        guard !candidates.isEmpty else { return [] }      // skip loading the lexicon
        guard let language = dominantLanguage(of: lines),
              let lexicon = NLEmbedding.wordEmbedding(for: language) else { return [] }
        return candidates.filter { lexicon.contains($0) }
    }

    /// The language most of the document is written in: each sampled
    /// line (see languageSampleLines) votes for its own language, weighted
    /// by its length. Ties go to the language whose code sorts first, so
    /// the answer never depends on dictionary order.
    static func dominantLanguage(of lines: [String]) -> NLLanguage? {
        let long = lines.filter { $0.count >= minimumBodyLineLength }
        guard !long.isEmpty else { return nil }
        let step = (long.count + languageSampleLines - 1) / languageSampleLines
        let recognizer = NLLanguageRecognizer()
        var votes: [NLLanguage: Int] = [:]
        for index in stride(from: 0, to: long.count, by: step) {
            recognizer.reset()
            recognizer.processString(long[index])
            if let language = recognizer.dominantLanguage { votes[language, default: 0] += long[index].count }
        }
        return votes.max { a, b in a.value != b.value ? a.value < b.value : a.key.rawValue > b.key.rawValue }?.key
    }

    // MARK: - Line spacing

    /// The median pitch, in body-line heights, of pairs that are
    /// certainly a wrapped line and its continuation: consecutive, same
    /// left edge, the first line long, the second starting lowercase and
    /// lower on the page. Nil with fewer than minimumWrappedPairs pairs.
    private static func wrappedLinePitch(_ runsByPage: [[[OCRBox]]], bodyHeight: CGFloat) -> CGFloat? {
        let tolerance = OCRLayout.alignTolerance * bodyHeight
        var pitches: [CGFloat] = []
        for run in runsByPage.joined() {
            for (a, b) in zip(run, run.dropFirst())
            where abs(a.x0 - b.x0) <= tolerance && (b.text.first?.isLowercase ?? false)
                && a.text.count >= minimumBodyLineLength && b.midY > a.midY {
                pitches.append((b.midY - a.midY) / bodyHeight)
            }
        }
        guard pitches.count >= minimumWrappedPairs else { return nil }
        return OCRLayoutHelpers.median(pitches)
    }
}

/// A watermark line found by its shape: its page, the page's size, its
/// box in page points (top-left origin, like OCRBox) and the height of
/// its letters.
nonisolated struct OCRWatermarkFootprint: Sendable {
    var page: Int
    var pageSize: CGSize
    var box: CGRect
    var glyphHeight: CGFloat
    /// The watermark's baseline angle (OCRBox.angle).
    var angle: CGFloat

    /// How far `point` (page points, top-left origin) lies from the
    /// watermark's centre line: the line through the middle of its box
    /// at its angle. Its letters lie within half a letter height of it.
    func distanceFromCentreLine(_ point: CGPoint) -> CGFloat {
        let radians = angle * .pi / 180
        // The angle is counter-clockwise with y up; here y runs down.
        let direction = CGVector(dx: cos(radians), dy: -sin(radians))
        let dx = point.x - box.midX, dy = point.y - box.midY
        return abs(dx * direction.dy - dy * direction.dx)
    }
}
