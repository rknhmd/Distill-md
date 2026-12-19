//
//  OCRFigures.swift
//  DistillCore
//
//  Figures on OCR'd pages, part of step 1 of the OCR layout pass (see
//  OCRLayoutPreparation). Vision reads a chart's or a diagram's labels
//  as a scatter of short lines ("Input", "40 kHz", "1200"), and the rest
//  of the pass used to treat them as text: they came out between the
//  paragraphs in Vision's order, a misread label set in a tall box
//  became a "#" heading, and a caption's "Figure N:" (set in the margin
//  column, like a clause number) was read apart from its title, so it
//  landed before the paragraph above it or inside a sentence.
//
//  This step takes each figure out of the page's line stream and puts
//  it back as one item: its caption, then the text Vision read inside
//  it, in a block of its own (see markdown(_:)). OCRLayout holds a
//  figure back while a paragraph carries on past it (onto the next
//  page), so a figure never lands inside a paragraph.
//
//  Where a figure is: tagged PDFs say so. PDFKit's text layer holds one
//  U+FFFC (object replacement character) per /Figure, and its selection
//  line carries the figure's bounds (OCRTextFusion.figureBoxes; the
//  boxes arrive in OCRLayoutPage.figureBoxes). Measured on the two
//  words-as-images documents (88 pages, 9 figures: raster pictures and
//  vector drawings alike), against hand-marked figure text: all 9
//  figures found, 118 of 118 label lines taken and no other line; the
//  only other boxes cover whole pages (cover art and backgrounds), which
//  maximumPageAreaFraction skips. Untagged pages (scans) get no figure
//  regions; three other detectors were measured and left out:
//    • a region grown from the "Figure N" caption over the lines that
//      don't look like body text found 8 of 9 figures, but took body
//      lines on 4 of them (a heading, a paragraph's last line, a list
//      item), which would move real text into a figure block;
//    • clusters of short scattered lines: 6 of 9 figures, label-line
//      precision 0.68, false figures on 6 table and handwriting pages;
//    • the page's own vector drawing and pictures: 9 of 9, but false
//      figures on 69 pages (every handwritten page's ink, ruled tables).
//
//  Captions are repaired on every OCR'd page, tagged or not:
//    • a "Figure 1:" Vision read as its own line joins the title on its
//      row (a label, like "8-2-1"; OCRLayoutPreparation.absorbLabels);
//    • a "Figure 2:" printed at the end of the line above its title, or
//      on a line of its own above it, moves down onto the title (not one
//      that ends a sentence of the paragraph above: "... are plotted
//      in" / "Figure 1.");
//    • a caption takes the lines the join ladder would have joined to it
//      in one paragraph, as in 2.2.0 (OCRLayout's rules: it stops before
//      a bullet, a numbered item or heading, or a new sentence after a
//      line that stopped short), but not a row of the figure's own labels
//      under it;
//    • the caption is then its own block, never joined to a paragraph.
//      One with no figure on its page stands where Vision read it.
//

import Foundation
import CoreGraphics

/// A figure taken out of an OCR'd page's line stream.
nonisolated struct OCRFigure: Sendable {
    /// The page the figure (or its caption) is on.
    var page: Int
    /// "Figure 3: Signal paths between two stations", or nil for a figure
    /// whose caption isn't on its page.
    var caption: String?
    /// The text Vision read inside the figure, row by row from the top,
    /// each row left to right.
    var labelRows: [[String]]
    /// A caption with no figure on its page: it stands where Vision read
    /// it, as its lines did in 2.2.0, and ends the paragraph before it.
    var standsWhereRead = false
}

nonisolated enum OCRFigureLayout {

    // MARK: - Thresholds

    /// Kill switch: false leaves captions and figure labels to the plain
    /// layout rules, as in 2.2.0.
    static let isEnabled = true

    /// Whether the text read inside a figure is written out after its
    /// caption (see markdown(_:)). False writes the caption alone.
    static let writesLabels = true

    /// A U+FFFC box covering more than this share of the page is cover
    /// art, a background or a full-page picture, not a figure in the
    /// text. Measured: the 4 full-page boxes cover 100% of their pages,
    /// the largest real figure 23%.
    static let maximumPageAreaFraction: CGFloat = 0.5

    /// A line belongs to a figure when its centre lies inside the
    /// figure's box grown by this many body-line heights: Vision pads its
    /// boxes, and labels sit right at a drawing's edge. Boxes this close
    /// to each other are one figure (a diagram and its caption strip can
    /// be separate boxes).
    static let regionPaddingInBodyLines: CGFloat = 0.5

    /// A caption pairs with a figure at most this many body-line heights
    /// above or below it, and the strip between them is the figure's: a
    /// band chart's tick labels sit just outside its tagged box.
    /// Measured: 0.7-3.0 on the 9 figures.
    static let captionMaximumGapInBodyLines: CGFloat = 5

    /// A paragraph's first line may start up to this many body-line
    /// heights right of the line below it (a first-line indent; 0.5 in
    /// is 3 body lines of 12 pt type), and still be the prose that a line
    /// starting "Figure 4." continues.
    static let paragraphIndentMaximumInBodyLines: CGFloat = 4

    // MARK: - Captions

    /// A caption: "Figure 3:", "Figure 3.", "Fig. 3 -", "Figure 2-1:" at
    /// the start of the line. Not "Figure 4 shows ..." or "Figure 4, which
    /// ..." (a sentence that starts with a reference to a figure).
    static func isCaption(_ text: String) -> Bool {
        OCRLayoutPatterns.figureCaption.prefixMatch(in: text) != nil
    }

    /// "Figure 1:" alone on a line: a label, like "8-2-1", that joins
    /// the title on its row (OCRLayoutPreparation.absorbLabels).
    static func isCaptionLabel(_ text: String) -> Bool {
        OCRLayoutPatterns.figureCaptionLabel.matches(text)
    }

    // MARK: - The step

    /// A figure and where it goes in the page's stream: right after the
    /// line in slot `insertAfter` (or where it was, if that slot is now
    /// empty), or first on the page when nil.
    struct Placed {
        var figure: OCRFigure
        var insertAfter: Int?
    }

    /// Repairs the page's captions and takes its figures out of `slots`
    /// (the page's lines in Vision's order, furniture removed; nil is a
    /// dropped line). Returns the figures with their places in the
    /// stream, and the caption lines taken out, one per printed line
    /// (evidence of the page's margins, like any long line).
    static func extract(_ slots: inout [OCRBox?], page: OCRLayoutPage,
                        context: OCRDocumentContext) -> (figures: [Placed], captions: [OCRBox]) {
        guard isEnabled else { return ([], []) }
        let padding = regionPaddingInBodyLines * context.bodyHeight
        let margin = OCRLayoutPreparation.rightMargin(slots.compactMap { $0 })
        let boxes = mergedBoxes(figureBoxes(of: page), padding: padding)
        let figureAreas = boxes.map { $0.insetBy(dx: -padding, dy: -padding) }

        // Captions first: the label joins its title, and a caption takes
        // its other lines, so each is one line from here on.
        OCRLayoutPreparation.absorbLabels(&slots, bodyHeight: context.bodyHeight, labels: isCaptionLabel)
        moveCaptionLabelsOntoTitles(&slots, margin: margin, figureAreas: figureAreas, context: context)
        let captions = slots.indices.filter { index in
            guard let line = slots[index] else { return false }
            return isCaption(line.text)
                && !continuesParagraph(line, slots: slots, margin: margin, figureAreas: figureAreas, context: context)
        }
        var captionLines: [OCRBox] = []
        if !captions.isEmpty {
            let ladder = LadderRegions(slots, page: page, context: context)
            for index in captions {
                captionLines += takeCaptionContinuation(index, &slots, ladder: ladder, boxes: boxes, context: context)
            }
        }

        // Each box takes the nearest caption above, below or inside it,
        // and the strip in between, unless a line of body text stands in
        // that strip (then the caption belongs to something else, such as
        // an untagged chart below the paragraph).
        var taken = Set<Int>()
        var found: [(figure: OCRFigure, span: CGRect)] = []
        var paired = Set<Int>()
        for box in boxes {
            let caption = captions.filter { !paired.contains($0) }.compactMap { index -> (index: Int, gap: CGFloat)? in
                guard let line = slots[index], line.x0 < box.maxX, line.x1 > box.minX,
                      !hasBodyText(between: box, and: line, slots: slots, padding: padding) else { return nil }
                let gap = max(0, box.minY - line.bottom, line.top - box.maxY)
                return gap <= captionMaximumGapInBodyLines * context.bodyHeight ? (index, gap) : nil
            }.min { $0.gap < $1.gap }?.index
            var region = box
            if let caption, let line = slots[caption] {
                paired.insert(caption)
                let top = min(box.minY, line.bottom), bottom = max(box.maxY, line.top)
                region = CGRect(x: box.minX, y: top, width: box.width, height: bottom - top)
            }

            // The figure's lines: every other line whose centre is inside
            // the region. A line wider than the region is text the box
            // happens to overlap, and one beside a caption under the box,
            // on its first row (the region's padded lower edge), is the
            // first line of the next column.
            let grown = region.insetBy(dx: -padding, dy: -padding)
            let captionLine = caption.flatMap { slots[$0] }
            let members = slots.indices.filter { index in
                guard let line = slots[index], !captions.contains(index), !taken.contains(index) else { return false }
                let isBesideCaption = captionLine.map { $0.top >= box.maxY && line.midY > $0.top } ?? false
                return grown.contains(CGPoint(x: (line.x0 + line.x1) / 2, y: line.midY)) && line.width <= grown.width
                    && !isBesideCaption
            }
            let lines = members.compactMap { slots[$0] }
            let covered = lines.reduce(box) { $0.union(rect(of: $1)) }
            let figure = OCRFigure(page: page.number, caption: captionLine?.text, labelRows: rows(lines))
            taken.formUnion(members)
            if let caption { taken.insert(caption) }
            // A picture with no caption and nothing to write (a photo
            // between list items) leaves no block, so it can't split
            // the text around it.
            if markdown(figure).isEmpty { continue }
            found.append((figure, captionLine.map { covered.union(rect(of: $0)) } ?? covered))
        }

        // A caption without a figure on its page (the figure is on the
        // next page, or the page is untagged) still stands on its own,
        // where Vision read it, as in 2.2.0. (Placed after the line above
        // it and held until that paragraph ended, it went after the
        // paragraph below when Vision read a chart above it as one line
        // of text, which then took that paragraph in.)
        var unpaired: [(figure: OCRFigure, slot: Int)] = []
        for index in captions where !paired.contains(index) {
            guard let line = slots[index] else { continue }
            unpaired.append((OCRFigure(page: page.number, caption: line.text, labelRows: [], standsWhereRead: true),
                             index))
            taken.insert(index)
        }

        // Out of the stream; each figure goes after the last line above
        // it, each caption of its own in its own slot, emptied here.
        for index in taken { slots[index] = nil }
        let placed = found.sorted { $0.span.minY < $1.span.minY }.map {
            Placed(figure: $0.figure, insertAfter: lastLine(above: $0.span, slots: slots))
        } + unpaired.map { Placed(figure: $0.figure, insertAfter: $0.slot) }
        return (placed, captionLines)
    }

    // MARK: - Figure boxes

    /// The page's tagged figure boxes in points, top-left origin, without
    /// the ones that cover most of the page.
    static func figureBoxes(of page: OCRLayoutPage) -> [CGRect] {
        let size = page.size
        return page.figureBoxes.map { box in
            CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height,
                   width: box.width * size.width, height: box.height * size.height)
        }.filter { box in
            box.width > 0 && box.height > 0
                && box.width * box.height <= maximumPageAreaFraction * size.width * size.height
        }
    }

    /// Boxes merged wherever they overlap or come within `padding`, top
    /// to bottom.
    static func mergedBoxes(_ boxes: [CGRect], padding: CGFloat) -> [CGRect] {
        var merged: [CGRect] = []
        for box in boxes {
            var current = box
            while let index = merged.firstIndex(where: { $0.insetBy(dx: -padding, dy: -padding).intersects(current) }) {
                current = current.union(merged.remove(at: index))
            }
            merged.append(current)
        }
        return merged.sorted { $0.minY < $1.minY }
    }

    /// Whether a line of body text (at least minimumBodyLineLength
    /// characters; a figure's labels are shorter) lies between `box` and
    /// `caption`: below the box (grown by `padding`) and above the
    /// caption, or the other way round, overlapping the box horizontally.
    static func hasBodyText(between box: CGRect, and caption: OCRBox, slots: [OCRBox?], padding: CGFloat) -> Bool {
        let top = caption.top >= box.maxY ? box.maxY + padding : caption.bottom
        let bottom = caption.top >= box.maxY ? caption.top : box.minY - padding
        return slots.contains { other in
            guard let line = other, line.text.count >= OCRDocumentContext.minimumBodyLineLength else { return false }
            return line.midY > top && line.midY < bottom && line.x0 < box.maxX && line.x1 > box.minX
        }
    }

    static func rect(of line: OCRBox) -> CGRect {
        CGRect(x: line.x0, y: line.top, width: line.width, height: line.bottom - line.top)
    }

    // MARK: - Caption repair

    /// A caption label that isn't on its title's row moves onto the title:
    /// the nearest line below it, within a paragraph pitch and overlapping
    /// it horizontally. Two cases:
    ///   • "... in 2 steps. Figure 2:" (the label printed at the end of the
    ///     line above its title, after a finished sentence; measured on
    ///     the failing document);
    ///   • "Figure 1:" alone on its line (no title on its row), unless it
    ///     is the end of a sentence in the paragraph above ("... the
    ///     totals are plotted in" / "Figure 1."; see continuesParagraph).
    static func moveCaptionLabelsOntoTitles(_ slots: inout [OCRBox?], margin: CGFloat?, figureAreas: [CGRect],
                                            context: OCRDocumentContext) {
        for index in slots.indices {
            guard let line = slots[index] else { continue }
            let label: String
            var rest: OCRBox?
            if isCaptionLabel(line.text) {
                if continuesParagraph(line, slots: slots, margin: margin, figureAreas: figureAreas, context: context) {
                    continue
                }
                label = line.text
            } else if let match = OCRLayoutPatterns.trailingFigureCaptionLabel.firstMatch(in: line.text),
                      let sentence = Range(match.range(at: 1), in: line.text),
                      let labelRange = Range(match.range(at: 2), in: line.text) {
                label = String(line.text[labelRange])
                var shortened = line
                shortened.text = String(line.text[sentence])
                // The sentence now ends where its text does, so the join
                // ladder doesn't read it as running to the margin.
                shortened.x1 = line.x0 + line.width * CGFloat(shortened.text.count) / CGFloat(max(1, line.text.count))
                rest = shortened
            } else {
                continue
            }

            let title = slots.indices.filter { other in
                guard other != index, let below = slots[other] else { return false }
                let pitch = (below.midY - line.midY) / context.bodyHeight
                return pitch > 0.5 && pitch <= context.paragraphPitch && below.x0 < line.x1 && below.x1 > line.x0
            }.min { slots[$0]!.top < slots[$1]!.top }
            guard let title, var titleLine = slots[title], !isCaption(titleLine.text),
                  titleLine.text.first.map({ $0.isUppercase || $0.isNumber }) == true else { continue }

            titleLine.text = label + " " + titleLine.text
            if rest == nil { titleLine.x0 = min(titleLine.x0, line.x0) }
            slots[title] = titleLine
            slots[index] = rest
        }
    }

    /// Whether `line` continues a paragraph rather than starting a
    /// caption ("... as shown in" / "Figure 4. The results ..." is one
    /// sentence): a line right above it, overlapping it, doesn't end a
    /// sentence, and either ran to the margin or is a line of body text
    /// that starts where `line` does, or a little to its right (a
    /// first-line indent): ragged-right text stops short of the margin
    /// mid-sentence. Not a line inside a figure (`figureAreas`, as for
    /// the figure's own lines in extract: its centre inside, and no wider
    /// than the area): a figure's labels are no paragraph, however long,
    /// and don't hold its caption back; a line of prose wider than the
    /// figure, whose box overlaps it, still does.
    static func continuesParagraph(_ line: OCRBox, slots: [OCRBox?], margin: CGFloat?, figureAreas: [CGRect],
                                   context: OCRDocumentContext) -> Bool {
        let tolerance = OCRLayout.alignTolerance * context.bodyHeight
        let indent = paragraphIndentMaximumInBodyLines * context.bodyHeight
        return slots.contains { other in
            guard let above = other else { return false }
            let pitch = (line.midY - above.midY) / context.bodyHeight
            let isInsideFigure = figureAreas.contains { area in
                area.contains(CGPoint(x: (above.x0 + above.x1) / 2, y: above.midY)) && above.width <= area.width
            }
            guard pitch > 0.5 && pitch <= context.paragraphPitch && above.x0 < line.x1 && above.x1 > line.x0
                    && !(above.text.last.map { ".!?:;".contains($0) } ?? false) && !isInsideFigure
            else { return false }
            let ranToMargin = margin.map { above.x1 >= $0 - tolerance } ?? false
            let isBodyLine = above.text.count >= OCRDocumentContext.minimumBodyLineLength
                && above.x0 >= line.x0 - tolerance && above.x0 <= line.x0 + indent
            return ranToMargin || isBodyLine
        }
    }

    /// A caption goes on to the next line, and so on, exactly where the
    /// join ladder would have joined the two lines in one paragraph, as it
    /// did in 2.2.0 (OCRJoinLadder.join, with the page's column regions
    /// as the ladder saw them then: LadderRegions). So a caption keeps
    /// every line 2.2.0 kept in its paragraph: one that wrapped, a
    /// centred pair, a lowercase line after one that stopped short (a
    /// caption in a column, or wrapped to a narrow figure), the sentence
    /// after one that ended a full line; and it stops where the ladder
    /// starts a new block: before a bullet, a numbered item or clause, a
    /// numbered heading, or a new sentence after a line that stopped
    /// short.
    /// Vision reads such a line on its own when it starts back in the
    /// label column (measured: a caption's last word, wrapped under the
    /// "Figure 6:" in the margin column), so the next line is the nearest
    /// one below within a paragraph pitch, starting no further left than
    /// the caption (or under it in lowercase), and not inside a figure,
    /// rather than the next in Vision's order. Returns the caption's
    /// lines, one per printed line.
    static func takeCaptionContinuation(_ index: Int, _ slots: inout [OCRBox?], ladder: LadderRegions,
                                        boxes: [CGRect], context: OCRDocumentContext) -> [OCRBox] {
        guard var caption = slots[index] else { return [] }
        let tolerance = OCRLayout.alignTolerance * context.bodyHeight
        func isOutsideFigures(_ line: OCRBox) -> Bool {
            !boxes.contains { $0.contains(CGPoint(x: (line.x0 + line.x1) / 2, y: line.midY)) }
        }
        // One place the caption stops before the ladder would: a short
        // line under a caption line that stopped short, between the
        // caption and the tagged figure below it, not in lowercase,
        // neither starting where the caption's line does nor centred
        // under it, and with another short line beside it on its row,
        // over that figure, is the figure's (a row of tick labels read
        // under the caption: "Q1", "100", "200"), as the strip between
        // a caption and its figure is (see extract). A short line alone
        // on its row is the caption's own (a hanging indent's last words).
        func isFigureLabel(_ line: OCRBox, slot: Int, under block: OCRLayoutBlock, first: OCRBox) -> Bool {
            guard let last = block.lines.last, line.text.count < OCRDocumentContext.minimumBodyLineLength,
                  !(line.text.first?.isLowercase ?? false) else { return false }
            let isAligned = abs(last.x0 - line.x0) <= tolerance
                || abs((last.x0 + last.x1) / 2 - (line.x0 + line.x1) / 2) <= tolerance
            func isInARow(over box: CGRect) -> Bool {
                slots.indices.contains { other in
                    guard other != index, other != slot, let label = slots[other],
                          label.text.count < OCRDocumentContext.minimumBodyLineLength else { return false }
                    return abs(label.midY - line.midY) <= 0.5 * min(label.height, line.height)
                        && label.x0 < box.maxX && label.x1 > box.minX
                }
            }
            return !isAligned && boxes.contains { box in
                box.minX < first.x1 && box.maxX > first.x0 && box.minY >= line.midY
                    && box.minY - first.bottom <= captionMaximumGapInBodyLines * context.bodyHeight
                    && isInARow(over: box)
            }
        }
        var first = caption
        first.region = ladder.region(ofSlot: index)
        var block = OCRLayoutBlock(page: first.page, lines: [first],
                                   headingLevel: OCRBlockClassifier.numberedHeadingLevel(
                                    first.text, page: first.page, box: first, region: ladder.region(of: first),
                                    context: context),
                                   marker: OCRBlockClassifier.marker(first.text))
        // Nor does it go past a line Vision split in two: the piece read on
        // its own (measured: a caption line's last two words, 0 pt from
        // the rest), right after the line on its row and in its column,
        // stays in the stream, and the lines below would jump ahead of it.
        // Not text of its own beside the caption: a line further away
        // than a word space, however wide (one body line; the column
        // gutters measured were 2.2 body lines and more), or one that
        // goes on below in its own column (the next column, the caption
        // of the figure beside, the paragraph beside a side caption), a
        // figure's label, another caption, or a lone label (a bullet, a
        // line number; a slot the ladder's view merged away).
        func hasPieceBeside(_ last: OCRBox) -> Bool {
            slots.indices.contains { other in
                guard other != index, let piece = slots[other], ladder.slotRegions[other] == last.region,
                      abs(piece.midY - last.midY) <= 0.5 * min(piece.height, last.height),
                      piece.x0 >= last.x1 - tolerance, piece.x0 - last.x1 <= context.bodyHeight,
                      isOutsideFigures(piece), !isCaption(piece.text),
                      !OCRLayoutPreparation.isLabel(piece.text) else { return false }
                return !slots.indices.contains { below in
                    guard below != other, let line = slots[below] else { return false }
                    let pitch = (line.midY - piece.midY) / context.bodyHeight
                    return pitch > 0.5 && pitch <= context.paragraphPitch
                        && line.x0 >= last.x1 - tolerance && line.x0 < piece.x1
                }
            }
        }
        while let last = block.lines.last, !hasPieceBeside(last) {
            let next = slots.indices.filter { other in
                guard other != index, let line = slots[other] else { return false }
                let pitch = (line.midY - last.midY) / context.bodyHeight
                // Or further left, under the caption, in lowercase: the
                // caption's sentence going on under a centred first line
                // or a first-line indent.
                let startsUnder = line.x0 >= caption.x0 - tolerance
                    || (line.x1 > caption.x0 && (line.text.first?.isLowercase ?? false))
                return pitch > 0.5 && pitch <= context.paragraphPitch
                    && startsUnder && line.x0 < caption.x1
                    && isOutsideFigures(line)
                    && !isCaption(line.text) && !OCRLayoutPreparation.isLabel(line.text)
            }.min { slots[$0]!.top < slots[$1]!.top }
            guard let next, var line = slots[next] else { break }
            line.region = ladder.region(ofSlot: next)
            let join = OCRJoinLadder.join(
                last, line, block: block, bMarker: OCRBlockClassifier.marker(line.text),
                bHeadingLevel: OCRBlockClassifier.numberedHeadingLevel(line.text, page: line.page, box: line,
                                                                       region: ladder.region(of: line),
                                                                       context: context),
                regions: [line.page: ladder.regions], context: context)
            guard join != .paragraphBreak, !(join == .softBreak && isFigureLabel(line, slot: next, under: block, first: first))
            else { break }
            // A space (or a rejoined hyphenation) after a wrapped line or
            // before a lowercase one (the sentence goes on), else a line
            // break: a centred title and the source note under it stay
            // two lines.
            let continuesLine = join == .space || (line.text.first?.isLowercase ?? false)
            caption.text = continuesLine ? OCRBlockRenderer.joinWrapped(caption.text, line.text, context: context)
                                         : caption.text + "\n" + line.text
            caption.bottom = max(caption.bottom, line.bottom)
            block.lines.append(line)
            block.joins.append(join)
            slots[next] = nil
        }
        slots[index] = caption
        return block.lines
    }

    /// The page's column regions as the join ladder saw them in 2.2.0:
    /// from every line on the page, lone labels merged, figures and
    /// captions still in place (OCRLayoutPreparation finds the regions
    /// the rest of the pass uses later, from the lines left).
    struct LadderRegions {
        var regions: [OCRRegion] = []
        /// Each slot's region. A slot not listed (a lone label merged into
        /// its line here) is in region 0 for region(ofSlot:); no caption
        /// line is one.
        var slotRegions: [Int: Int] = [:]

        init(_ slots: [OCRBox?], page: OCRLayoutPage, context: OCRDocumentContext) {
            var merged = slots
            OCRLayoutPreparation.absorbLabels(&merged, bodyHeight: context.bodyHeight)
            let kept = merged.indices.filter { merged[$0] != nil }
            let lines = kept.map { merged[$0]! }
            let columns = OCRLayoutPreparation.columnRegions(lines, bodyHeight: context.bodyHeight,
                                                              pageHeight: page.size.height)
            for (regionIndex, members) in columns.enumerated() {
                for member in members { slotRegions[kept[member]] = regionIndex }
                let memberLines = members.map { lines[$0] }
                regions.append(OCRRegion(left: memberLines.map(\.x0).min() ?? 0,
                                         rightMargin: OCRLayoutPreparation.rightMargin(memberLines)))
            }
        }

        func region(ofSlot index: Int) -> Int { slotRegions[index] ?? 0 }

        func region(of line: OCRBox) -> OCRRegion? {
            regions.indices.contains(line.region) ? regions[line.region] : nil
        }
    }

    // MARK: - Placement and labels

    /// The slot of the last line, in stream order, that ends above the
    /// figure's top and overlaps it horizontally: the figure goes right
    /// after it. Nil when there is none (the figure starts the page).
    /// (Not "before the first line below": a margin label Vision reads
    /// ahead of the text would pull the figure up.)
    static func lastLine(above span: CGRect, slots: [OCRBox?]) -> Int? {
        slots.indices.last { index in
            guard let line = slots[index] else { return false }
            return line.bottom <= span.minY + 1 && line.x0 < span.maxX && line.x1 > span.minX
        }
    }

    /// The figure's lines as rows, top to bottom, each left to right. A
    /// line joins the row above when their centres are within half the
    /// smaller height of each other. (Centres, not overlap: one tall
    /// misread spanning several rows would chain them all together.)
    static func rows(_ lines: [OCRBox]) -> [[String]] {
        var rows: [[OCRBox]] = []
        for line in lines.sorted(by: { $0.midY < $1.midY }) {
            if let anchor = rows.last?.first, abs(line.midY - anchor.midY) <= 0.5 * min(anchor.height, line.height) {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.map { $0.sorted { $0.x0 < $1.x0 }.map(\.text) }
    }

    // MARK: - Markdown

    /// The figure as Markdown: the caption as its own paragraph, then the
    /// text read inside the figure as a quote that says where it came
    /// from, one row per line, the labels on a row separated by " · ".
    /// The quote keeps that text apart from the document's prose, and no
    /// label can become a heading or a list item (each row is escaped).
    static func markdown(_ figure: OCRFigure) -> String {
        var parts: [String] = []
        if let caption = figure.caption { parts.append(OCRBlockRenderer.escapingMarkdownSyntax(caption)) }
        if writesLabels, !figure.labelRows.isEmpty {
            let rows = figure.labelRows.map { OCRBlockRenderer.escapingMarkdownSyntax($0.joined(separator: " · ")) }
            parts.append((["*Text in the figure (OCR):*"] + rows).map { "> " + $0 }.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n")
    }
}
