//
//  OCRDarkPage.swift
//  DistillCore
//
//  A second look at pages printed light-on-dark: covers, contents
//  pages and back covers on a dark background. Vision reads most light
//  text on a dark page, but not all of it, and what it drops depends on
//  the polarity. Measured on the five dark pages of two words-as-images
//  documents (both covers, a contents page, both back covers), the
//  shipped render against its negative:
//
//    • the normal render garbled the publisher's name in Arabic on one
//      cover (confidence 0.3) and dropped it from the other; the
//      negative read both exactly (confidence 1.0);
//    • the negative dropped a three-letter logo from a back cover, and
//      a section number and a page number from the contents page, all
//      of which the normal render read.
//
//  Neither render alone reads everything, so a dark page is read twice
//  and the two readings are merged: the normal render's lines stay, in
//  their order; a line only the negative found is added, unless Vision
//  is unsure of it; and a line both read is replaced only when the
//  negative reads all of it, more confidently. Tables still come from
//  the normal render alone (PDFOCR).
//
//  Pages that aren't dark are untouched, and cost one pass over a
//  sample of their pixels (0.4 ms a page, measured; the render itself
//  takes about 130 ms). A dark page costs a second render (25-55 ms)
//  and a second text request (about 0.1-0.2 s).
//

import Foundation
import CoreGraphics

nonisolated enum OCRDarkPage {

    // MARK: - Thresholds

    /// A pixel is dark when its grey level is below this. 96 is the
    /// lowest grey PDFPageRenderer.colourAwareGray gives a light colour,
    /// so light, saturated paint (yellow, cyan) never counts as dark.
    static let darkGrayLevel: UInt8 = 96

    /// A page is dark when at least this share of it is dark. Measured
    /// on the two words-as-images documents (88 pages): the five dark
    /// pages are 97-100% dark; every other page, navy table headers and
    /// figures included, at most 7%. (Dark table headers on light pages
    /// were tried too: reading them in negative changed no table.)
    static let minimumDarkShare = 0.5

    /// Every `sampleStride`-th pixel of every `sampleStride`-th row is
    /// looked at: a 216 dpi Letter page still gives about 270,000
    /// samples.
    static let sampleStride = 4

    /// Two readings are of the same line when their boxes overlap by at
    /// least this intersection-over-union.
    static let sameLineOverlap: CGFloat = 0.5

    /// A line counts as already read when lines of comparable height
    /// (at most this many times taller or shorter) cover at least half
    /// of its box between them: one reading may split a line that the
    /// other reads whole. The height limit keeps a diagonal watermark,
    /// whose upright box spans much of the page, from hiding the lines
    /// under it.
    static let comparableHeightRatio: CGFloat = 2
    static let coveredAreaFraction: CGFloat = 0.5

    /// A line only the negative found is added when Vision is at least
    /// this confident in it (its accurate confidences come in steps:
    /// 0.3, 0.5, 1.0). Measured: the three lines added on the two
    /// documents scored 0.5-1.0; on a synthetic dark photo with no text,
    /// the negative read two stray glyphs at 0.3.
    static let minimumAddedConfidence: Float = 0.5

    /// The negative's reading replaces a line only when it spans at least
    /// this share of the line's width: a confident reading of part of the
    /// line would lose the rest. Measured: the swap on the two documents
    /// spans 0.97 of the line; on a synthetic dark page, a reading that
    /// left out the line's first four words spanned 0.73.
    static let minimumSwapSpan: CGFloat = 0.9

    // MARK: - Detection

    /// Whether most of an 8-bit grey image (PDFPageRenderer's
    /// colourAwareGray output) is dark. False for any other pixel format.
    static func isDark(_ image: CGImage) -> Bool {
        guard image.bitsPerPixel == 8, image.bitsPerComponent == 8,
              let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return false }
        let length = CFDataGetLength(data)
        var samples = 0, dark = 0
        for y in stride(from: 0, to: image.height, by: sampleStride) {
            let row = y * image.bytesPerRow
            for x in stride(from: 0, to: image.width, by: sampleStride) where row + x < length {
                samples += 1
                if bytes[row + x] < darkGrayLevel { dark += 1 }
            }
        }
        return samples > 0 && Double(dark) >= minimumDarkShare * Double(samples)
    }

    // MARK: - Merging

    /// A recognised line and Vision's confidence in it (0...1).
    struct ScoredLine: Sendable {
        var line: OCRLine
        var confidence: Float
    }

    /// The normal render's lines with the negative's improvements: see
    /// the header and the merging thresholds. Lines are added in reading
    /// order, before the first line that sits below them and shares some
    /// of their width (at the end if none does).
    static func merged(_ primary: [ScoredLine], with negative: [ScoredLine]) -> [ScoredLine] {
        var result = primary
        for candidate in negative {
            let box = candidate.line.box
            let readers = result.indices.filter { index in
                let other = result[index].line.box
                return other.intersects(box) && other.height <= comparableHeightRatio * box.height
                    && box.height <= comparableHeightRatio * other.height
            }
            let coveredArea = readers.reduce(CGFloat(0)) { $0 + area(result[$1].line.box.intersection(box)) }
            if coveredArea < coveredAreaFraction * area(box) {
                // Read by the negative only: add it.
                guard candidate.confidence >= minimumAddedConfidence else { continue }
                let below = result.firstIndex { other in
                    other.line.box.maxY < box.midY
                        && other.line.box.minX < box.maxX && box.minX < other.line.box.maxX
                }
                result.insert(candidate, at: below ?? result.endIndex)
            } else if let same = readers.max(by: { overlap(result[$0].line.box, box) < overlap(result[$1].line.box, box) }),
                      overlap(result[same].line.box, box) >= sameLineOverlap,
                      candidate.confidence > result[same].confidence,
                      result[same].line.box.intersection(box).width >= minimumSwapSpan * result[same].line.box.width {
                // Read by both, the negative more confidently: swap it in.
                result[same] = candidate
            }
        }
        return result
    }

    private static func area(_ box: CGRect) -> CGFloat {
        box.isNull ? 0 : box.width * box.height
    }

    /// Intersection over union of two boxes (0 when they don't meet).
    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let sharedArea = area(a.intersection(b))
        let union = area(a) + area(b) - sharedArea
        return union > 0 ? sharedArea / union : 0
    }
}
