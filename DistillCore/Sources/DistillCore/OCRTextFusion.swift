//
//  OCRTextFusion.swift
//  DistillCore
//
//  On a page whose words are images, the text layer still holds a few
//  real glyphs: page numbers, and the bullets of list items. Vision
//  reads most of them, but not all. Measured on the failing document:
//  Vision missed the "-" before "Option 2" ... "Option 5" on pages 5-7,
//  so those options lost their list markers and nesting; with the text
//  layer's own "-" added back, the Options 1-6 list matched the
//  reference exactly (3 levels). Page numbers come back too, so the
//  layout pass can recognise and drop them as furniture.
//
//  So: every text-layer line that no OCR line already covers is added
//  to the page, after Vision's lines. The layout pass then merges a lone
//  bullet into the text beside it (OCRLayoutPreparation.absorbLabels),
//  wherever it sits in the order.
//

import Foundation
import CoreGraphics
import PDFKit

nonisolated enum OCRTextFusion {

    /// A text-layer line is already read when at least half of its box
    /// lies inside one OCR line's box. Vision's boxes are padded, so a
    /// glyph Vision read sits well inside them; a missed bullet sits
    /// beside the box, not in it.
    static let coveredAreaFraction: CGFloat = 0.5

    /// The page's blocks with the uncovered text-layer lines appended as
    /// one last .lines block. Unchanged when there are none.
    static func fuse(_ ocrPage: OCRPage, with page: PDFPage, renderedSize: CGSize) -> [OCRBlock] {
        let tableBoxes = ocrPage.blocks.compactMap { block -> CGRect? in
            if case .table(_, let box, _) = block { return box }
            return nil
        }
        let extra = uncoveredTextLayerLines(of: page, renderedSize: renderedSize,
                                            ocrLines: ocrPage.lines, tableBoxes: tableBoxes)
        return extra.isEmpty ? ocrPage.blocks : ocrPage.blocks + [.lines(extra)]
    }

    /// The bounds of the page's tagged figures, normalized like Vision's
    /// boxes. PDFKit's text layer holds one U+FFFC (object replacement
    /// character) for each /Figure of a tagged PDF, and that selection
    /// line carries the figure's bounds (measured: 9 of 9 figures on two
    /// words-as-images documents, pictures and vector drawings alike;
    /// an untagged PDF's pictures get none). OCRFigureLayout takes the
    /// lines inside them out of the text flow.
    static func figureBoxes(of page: PDFPage, renderedSize: CGSize) -> [CGRect] {
        guard renderedSize.width > 0, renderedSize.height > 0 else { return [] }
        return autoreleasepool {
            guard let selection = page.selection(for: page.bounds(for: .mediaBox)) else { return [] }
            let toRendered = page.transform(for: .mediaBox)      // as in uncoveredTextLayerLines
            return selection.selectionsByLine().compactMap { line -> CGRect? in
                let scalars = (line.string ?? "").unicodeScalars.filter { !$0.properties.isWhitespace }
                guard !scalars.isEmpty, scalars.allSatisfy({ $0 == "\u{FFFC}" }) else { return nil }
                let rect = line.bounds(for: page).applying(toRendered)
                return CGRect(x: rect.minX / renderedSize.width, y: rect.minY / renderedSize.height,
                              width: rect.width / renderedSize.width, height: rect.height / renderedSize.height)
            }
        }
    }

    /// The text-layer lines (PDFKit's selectionsByLine, U+FFFC removed)
    /// that no OCR line covers, as OCRLines in the same coordinates as
    /// Vision's boxes. Lines inside a table are skipped, so nothing is
    /// ever added to a table.
    static func uncoveredTextLayerLines(of page: PDFPage, renderedSize: CGSize,
                                        ocrLines: [OCRLine], tableBoxes: [CGRect]) -> [OCRLine] {
        guard renderedSize.width > 0, renderedSize.height > 0 else { return [] }
        return autoreleasepool {
            guard let selection = page.selection(for: page.bounds(for: .mediaBox)) else { return [] }
            // PDFKit reports line bounds in page space; the rendered
            // image is the media box with the page's /Rotate applied and
            // its origin moved to 0,0 (PDFPageRenderer), which is what
            // this transform does.
            let toRendered = page.transform(for: .mediaBox)

            return selection.selectionsByLine().compactMap { line -> OCRLine? in
                let text = PDFConverter.removingObjectReplacementCharacters(line.string ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }

                let rect = line.bounds(for: page).applying(toRendered)
                let box = CGRect(x: rect.minX / renderedSize.width, y: rect.minY / renderedSize.height,
                                 width: rect.width / renderedSize.width, height: rect.height / renderedSize.height)
                let centre = CGPoint(x: box.midX, y: box.midY)
                let margin = OCRTableGrid.lineCaptureMargin
                if tableBoxes.contains(where: { $0.insetBy(dx: -margin, dy: -margin).contains(centre) }) { return nil }

                let area = box.width * box.height
                let isCovered = ocrLines.contains { ocrLine in
                    let overlap = ocrLine.box.intersection(box)
                    return !overlap.isNull && overlap.width * overlap.height >= coveredAreaFraction * area
                }
                return isCovered ? nil : OCRLine(text: text, box: box)
            }
        }
    }
}
