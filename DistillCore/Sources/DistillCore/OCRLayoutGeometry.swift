//
//  OCRLayoutGeometry.swift
//  DistillCore
//
//  The working types of the OCR layout pass (see OCRLayout.swift): the
//  page as the pass receives it, and each recognised line converted from
//  Vision's normalized, bottom-left-origin box into page points with a
//  TOP-left origin. Top-down coordinates read like the page does ("top"
//  grows as the eye moves down), which keeps the layout rules readable.
//

import Foundation
import CoreGraphics

/// One OCR'd page, as the layout pass receives it.
nonisolated struct OCRLayoutPage: Sendable {
    /// 1-based physical page number in the PDF. Used to vote on printed
    /// page numbers and to tell consecutive pages apart.
    var number: Int
    /// Page size in points as rendered for OCR (PDFPageRenderer.renderedSize):
    /// a page with /Rotate 90 is landscape. Vision's normalized boxes are
    /// fractions of this size.
    var size: CGSize
    /// Stage 2's block stream (plain lines and accepted tables, in
    /// Vision's order) with the uncovered text-layer lines fused in at
    /// the end (OCRTextFusion).
    var blocks: [OCRBlock]
    /// The page's tagged figures (OCRTextFusion.figureBoxes): normalized,
    /// bottom-left origin, like OCRLine.box. Empty on untagged pages.
    var figureBoxes: [CGRect] = []
    /// The page is handwriting drawn as vector ink (PDFInkCensus): its
    /// hand-drawn bullets are recovered by geometry (OCRHandDrawnBullets).
    var isHandwritten = false
}

/// A recognised line in page points, top-left origin.
nonisolated struct OCRBox: Sendable {
    var text: String
    /// Left and right edges.
    var x0: CGFloat
    var x1: CGFloat
    /// Distance of the top and bottom edges from the top of the page.
    var top: CGFloat
    var bottom: CGFloat
    /// The line's own height. Kept separately from bottom - top because
    /// merging a label into the line (OCRLayoutPreparation.absorbLabels)
    /// can stretch top and bottom; the text's size doesn't change.
    var height: CGFloat
    /// The page the line is on.
    var page: Int
    /// Which column region of its page the line belongs to (index into
    /// that page's OCRRegion list). 0 on single-column pages.
    var region = 0
    /// A line standing alone in the header or footer band that was kept
    /// (not furniture): a letterhead, a one-off footer. It never joins a
    /// paragraph across a page break.
    var isIsolatedMarginLine = false
    /// The baseline's slant in degrees, counter-clockwise: 0 for upright
    /// text, about 45 for a diagonal watermark, ±90 for sideways text
    /// (see baselineAngle). Nil when Vision gave no outline (text-layer
    /// lines).
    var angle: CGFloat?
    /// The height of the letters measured across the slant, in points.
    /// For upright text it matches `height`; for a diagonal line `height`
    /// is the upright box around it, which grows with the line's length.
    /// Nil when Vision gave no outline.
    var glyphHeight: CGFloat?

    var midY: CGFloat { (top + bottom) / 2 }
    var width: CGFloat { x1 - x0 }

    /// A line whose baseline slants at least this much is slanted. Not
    /// less: a page scanned crooked tilts its lines a few degrees
    /// (measured: up to 10° on a handwritten sheet), and those are body
    /// text. Every watermark measured slants 44.7°-45.3°.
    static let minimumRotationDegrees: CGFloat = 20

    init(_ line: OCRLine, pageNumber: Int, pageSize: CGSize) {
        // U+FFFC is a picture's placeholder, never text (see
        // PDFConverter.cleanPageText). A line that held only U+FFFC
        // becomes empty and is skipped by the layout pass.
        text = PDFConverter.removingObjectReplacementCharacters(line.text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        x0 = line.box.minX * pageSize.width
        x1 = line.box.maxX * pageSize.width
        top = (1 - line.box.maxY) * pageSize.height
        bottom = (1 - line.box.minY) * pageSize.height
        height = line.box.height * pageSize.height
        page = pageNumber
        if let outline = line.outline {
            let leftEdge = CGVector(dx: (outline.topLeft.x - outline.bottomLeft.x) * pageSize.width,
                                    dy: (outline.topLeft.y - outline.bottomLeft.y) * pageSize.height)
            angle = Self.baselineAngle(of: outline, pageSize: pageSize)
            glyphHeight = hypot(leftEdge.dx, leftEdge.dy)
        }
    }

    /// The baseline's direction in degrees, counter-clockwise from "left
    /// to right": 0 upright, +90 reading upwards, -90 downwards, ±180
    /// upside down. Measured in points, not normalized units: the page
    /// isn't square, so a normalized 45° would be a different angle on
    /// paper.
    static func baselineAngle(of outline: OCRLineOutline, pageSize: CGSize) -> CGFloat {
        let dx = (outline.bottomRight.x - outline.bottomLeft.x) * pageSize.width
        let dy = (outline.bottomRight.y - outline.bottomLeft.y) * pageSize.height
        return atan2(dy, dx) * 180 / .pi
    }

    /// Text far too narrow for its character count is turned on its
    /// side or set diagonally (a "DRAFT" watermark, a sideways margin
    /// label): Vision reports its box as an upright rectangle, so it
    /// comes out tall and thin. Upright text runs about 0.4-0.6 of its
    /// height per character; below 0.15 it can't be upright. Needs 4+
    /// characters so short labels ("1", "ii") never count.
    ///
    /// A short diagonal fragment slips through: its box is nearly square
    /// (measured: "SPEC" 0.25, "lublic" 0.167). isSlanted catches those.
    var isRotated: Bool {
        text.count >= 4 && height > 0 && width / (height * CGFloat(text.count)) < 0.15
    }

    /// How far the baseline is from the nearest axis, 0-45°: 0 for
    /// upright, sideways (±90°) and upside-down text, 45 for a diagonal
    /// watermark. Nil when Vision gave no outline.
    var offAxisDegrees: CGFloat? {
        angle.map { angle in
            let past = abs(angle).truncatingRemainder(dividingBy: 90)
            return min(past, 90 - past)
        }
    }

    /// Vision's outline runs at least minimumRotationDegrees away from
    /// every axis: diagonal, not tilted, sideways or upside down. Used
    /// only with a letter-size test (OCRLayoutContext.isFurniture), never
    /// on its own: small slanted text (a chart's 45° axis labels) is
    /// content.
    var isSlanted: Bool {
        offAxisDegrees.map { $0 >= Self.minimumRotationDegrees } ?? false
    }

    /// The shape of a watermark: tall and thin (isRotated) and, when
    /// Vision gave an outline, diagonal. Sideways text is tall and thin
    /// too, but it is content (a landscape table printed sideways on a
    /// portrait page); dropping it as a watermark lost whole pages in
    /// review. Every watermark measured slants 44.7-45.3°. Lines without
    /// an outline (text-layer lines) are judged by shape alone.
    var isRotatedDiagonally: Bool {
        isRotated && (offAxisDegrees.map { $0 >= Self.minimumRotationDegrees } ?? true)
    }
}

/// A column region of one page: where its lines start, and its right
/// margin, which decides whether a line ran all the way across (and so
/// was wrapped) or stopped short (and so ended a paragraph).
nonisolated struct OCRRegion: Sendable {
    /// The leftmost line start in the region.
    var left: CGFloat
    /// Nil when the region has too few long lines to tell where its
    /// margin is (see OCRLayoutPreparation.rightMargin).
    var rightMargin: CGFloat?

    var width: CGFloat? { rightMargin.map { $0 - left } }
}

/// Small helpers shared by the layout files.
nonisolated enum OCRLayoutHelpers {

    /// The middle value, or the mean of the two middle values for an
    /// even count. Nil when there are no values.
    static func median(_ values: [CGFloat]) -> CGFloat? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }

    /// Whether most of the line's letters are Hebrew or Arabic. The
    /// layout rules compare left edges, which only mean "indent" for
    /// left-to-right text, so these lines keep their line breaks.
    static func isRightToLeft(_ text: String) -> Bool {
        var rightToLeft = 0, letters = 0
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            letters += 1
            switch scalar.value {
            case 0x0590...0x08FF,   // Hebrew, Arabic, Syriac, Thaana, N'Ko, ...
                 0xFB1D...0xFDFF,   // Hebrew and Arabic presentation forms
                 0xFE70...0xFEFF:   // Arabic presentation forms B
                rightToLeft += 1
            default:
                break
            }
        }
        return letters > 0 && rightToLeft * 2 > letters
    }

    /// Chinese, Japanese and fullwidth characters, which are written
    /// without spaces between words: a wrapped CJK line rejoins with no
    /// space.
    static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x303F,   // CJK punctuation
             0x3040...0x30FF,   // Hiragana, Katakana
             0x3400...0x9FFF,   // CJK ideographs (incl. extension A)
             0xF900...0xFAFF,   // CJK compatibility ideographs
             0xFF00...0xFFEF:   // fullwidth forms
            return true
        default:
            return false
        }
    }
}
