//
//  PDFPageRoute.swift
//  DistillCore
//
//  Decides, per PDF page, whether PDFConverter keeps the page's text
//  layer or OCRs the rendered page instead.
//
//  The text layer is always preferred when it's real: it's exact, fast,
//  and the same every run (Vision OCR is not — measured: two identical
//  runs can differ by a few characters). OCR is for pages whose words
//  aren't in the text layer:
//
//    • scans and exported images, where the layer is (nearly) empty;
//    • pages whose words are painted as stencil images (see
//      PDFImageCensus), where the layer holds only page numbers and
//      bullets but can still be long enough to pass the length check.
//

import Foundation
import PDFKit

nonisolated enum PDFPageRoute: Equatable {

    /// Use the text layer as-is.
    case textLayer
    /// The layer is (nearly) empty: any non-empty OCR result wins.
    case ocr
    /// The words look painted as images. OCR replaces the layer only if
    /// it reads more meaningful words than the layer has. So a false
    /// alarm costs one OCR pass, and replaces the exact layer with OCR
    /// text only when OCR reads more words than the layer holds (a page
    /// of 5+ stencil icons whose text layer has fewer words than that,
    /// and whose icons OCR reads as words, would be one).
    case ocrIfMoreWordsThan(Int)

    // MARK: - Thresholds

    /// A page whose text layer has fewer characters than this is treated
    /// as image-only. (Scans often carry a few stray glyphs of "text".)
    /// Unchanged since 1.0.
    static let minimumTextLayerLength = 10

    /// The census can only override a text layer once the page paints
    /// at least this many word-run stencils. Measured: the failing
    /// document's pages paint 12-140 each, and no text page in the test
    /// set (153 pages) paints any, so every minimum from 1 to 12 gave
    /// the same results. 5 keeps a page with a handful of stencil icons
    /// or checkboxes on the text layer.
    static let minimumGlyphRunImages = 5

    /// ...or at least this many line-shaped ones (see
    /// PDFImageCensus.lineShapedGlyphRunCount), however few stencils
    /// the page paints in all: two runs of words are text, not a handful
    /// of icons. Measured: a words-as-images cover paints its title as
    /// just 4 stencils (two whole lines, then a month and a year) over a
    /// background picture, and its text layer holds only a web address,
    /// so with the plain minimum the title was lost. Square icons are
    /// never line-shaped, so the icon pages above still keep their layer.
    /// On 216 pages (both words-as-images documents, three handwritten
    /// lecture PDFs, a text PDF, the harness fixtures) this changed the
    /// route of that cover only.
    static let minimumLineShapedGlyphRuns = 2

    // MARK: - Decision

    /// `layerText` must already be cleaned by PDFConverter.cleanPageText
    /// (which also strips U+FFFC). The image census only runs for pages
    /// that pass the length check, so scans cost nothing extra.
    static func choose(layerText: String, page: PDFPage) -> PDFPageRoute {
        guard layerText.count >= minimumTextLayerLength else { return .ocr }
        guard let cgPage = page.pageRef else { return .textLayer }

        // A census that stopped at one of its caps (a broken or hostile
        // content stream) saw only part of the page: keep the layer, as
        // 2.1.1 did.
        let census = PDFImageCensus.scan(cgPage)
        guard census.isComplete else { return .textLayer }
        let glyphRuns = census.glyphRunCount
        guard glyphRuns >= minimumGlyphRunImages
                || census.lineShapedGlyphRunCount >= minimumLineShapedGlyphRuns else { return .textLayer }

        // At least as many painted word runs as real words: the words
        // are images.
        // (A page with a few stencil logos and a paragraph of real text
        // has far more words than stencils and keeps its layer.)
        let layerWords = meaningfulWordCount(layerText)
        guard glyphRuns >= layerWords else { return .textLayer }
        return .ocrIfMoreWordsThan(layerWords)
    }

    /// Whether this route takes the OCR result over the text layer.
    /// An empty result (OCR failed or found nothing) never wins.
    func accepts(ocrText: String) -> Bool {
        switch self {
        case .textLayer:
            return false
        case .ocr:
            return !ocrText.isEmpty
        case .ocrIfMoreWordsThan(let layerWords):
            return Self.meaningfulWordCount(ocrText) > layerWords
        }
    }

    // MARK: - Word counting

    /// Tokens a reader would call words: at least two letters. Page
    /// numbers, bullets, and lone symbols don't count. Placeholder
    /// characters are skipped for counting only (the text itself is not
    /// changed): U+FFFC/U+FFFD, private-use glyphs, controls, and
    /// invisible format characters.
    static func meaningfulWordCount(_ text: String) -> Int {
        var count = 0
        for token in text.split(whereSeparator: \.isWhitespace) {
            var letters = 0
            for scalar in token.unicodeScalars where !isPlaceholder(scalar) {
                if scalar.properties.isAlphabetic { letters += 1 }
                if letters >= 2 { break }
            }
            if letters >= 2 { count += 1 }
        }
        return count
    }

    private static func isPlaceholder(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0xFFFC, 0xFFFD,              // object replacement, replacement character
             0xE000...0xF8FF,             // private use (font-specific glyphs)
             0xF0000...0x10FFFF:          // supplementary private use
            return true
        default:
            break
        }
        switch scalar.properties.generalCategory {
        case .control, .format:
            return true
        default:
            return false
        }
    }
}
