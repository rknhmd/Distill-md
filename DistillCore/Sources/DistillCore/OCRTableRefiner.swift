//
//  OCRTableRefiner.swift
//  DistillCore
//
//  Second look at doubtful cells of an accepted table. Reading a whole
//  page, Vision drops lone short tokens and misreads acronyms that a
//  watermark crosses. Measured in the failing document: the acronym
//  column lost "MCC" entirely, and a busier render read it as Cyrillic
//  "мес". Re-reading just that cell, cropped and set on white paper,
//  read MCC/NR/PFD/PNC/TRP correctly (41-79 ms each) and made all 15
//  acronym rows exact.
//
//  Only cells that are empty, or short and in a different script from the
//  rest of the table, are re-read, and a re-read is kept only if it fits
//  the table's script. A cell's text is never made worse.
//

import Foundation
import CoreGraphics
import Vision

nonisolated enum OCRTableRefiner {

    // MARK: - Thresholds

    /// Cells re-read per page, across all of its tables. Each re-read
    /// costs 40-95 ms (measured), so this caps the extra time at about
    /// one second per page. The failing document needed 4 in total.
    static let cellBudgetPerPage = 12

    /// A non-empty cell is only doubtful if it's this short: an acronym,
    /// a code, a number. The measured misreading was 3 letters ("мес"
    /// for "MCC"); longer text in another script is more likely real.
    static let maximumDoubtfulLength = 12

    /// The crop is the cell's column width x its row height, padded by
    /// 0.3 of the table's median line height so glyphs at the cell edge
    /// aren't clipped.
    static let cropPaddingInLineHeights: CGFloat = 0.3

    /// White margin around the crop: half its height, at least 16 px.
    /// Vision reads a short crop more reliably with paper around it than
    /// with the table rules as the only ink at its edge.
    static let minimumQuietMargin = 16

    // MARK: - Refinement

    /// Re-reads the doubtful cells of `grid`, spending from `budget`.
    /// `image` is the rendered page the grid was read from.
    static func refine(_ grid: OCRTableGrid, in image: CGImage, budget: inout Int) async -> OCRTableGrid {
        var refined = grid
        let original = grid.rowTexts
        let tableScript = OCRScript.dominant(in: original.flatMap { $0 }.joined())
        let lineHeight = OCRTableGuards.median(grid.cells.flatMap { $0.flatMap { $0 } }.map(\.box.height))

        for row in 0..<grid.rowCount {
            for column in 0..<grid.columnCount where budget > 0 {
                let text = original[row][column]
                let script = OCRScript.dominant(in: text)
                let doubtful = text.isEmpty
                    || (text.count <= maximumDoubtfulLength && script != tableScript && script != .none)
                guard doubtful,
                      let rect = cellRect(grid, row: row, column: column,
                                          padding: lineHeight * cropPaddingInLineHeights)
                else { continue }

                budget -= 1
                guard let reread = await read(rect, in: image),
                      reread != text,
                      [tableScript, .none].contains(OCRScript.dominant(in: reread))
                else { continue }
                refined.cells[row][column] = [OCRLine(text: reread, box: rect)]
            }
        }
        return refined
    }

    /// A cell's rectangle: its column's horizontal extent x its row's
    /// vertical extent, both taken from the cells that do have lines, so
    /// an empty cell still gets a rectangle. Clipped to the page; nil
    /// when the column or the row has no lines at all.
    private static func cellRect(_ grid: OCRTableGrid, row: Int, column: Int, padding: CGFloat) -> CGRect? {
        let columnBoxes = (0..<grid.rowCount).flatMap { grid.cells[$0][column] }.map(\.box)
        let rowBoxes = (0..<grid.columnCount).flatMap { grid.cells[row][$0] }.map(\.box)
        guard let left = columnBoxes.map(\.minX).min(), let right = columnBoxes.map(\.maxX).max(),
              let bottom = rowBoxes.map(\.minY).min(), let top = rowBoxes.map(\.maxY).max()
        else { return nil }
        let padded = CGRect(x: left - padding, y: bottom - padding,
                            width: right - left + 2 * padding, height: top - bottom + 2 * padding)
        let clipped = padded.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        return clipped.isEmpty ? nil : clipped
    }

    /// OCRs one normalized rectangle of the page image. Nil if nothing
    /// was read.
    private static func read(_ rect: CGRect, in image: CGImage) async -> String? {
        // The one place a box meets pixels: CGImage rows run top-down,
        // OCRLine boxes bottom-up, and Vision converts between them.
        let size = CGSize(width: image.width, height: image.height)
        let pixels = NormalizedRect(normalizedRect: rect).toImageCoordinates(size, origin: .upperLeft).integral
        guard let crop = image.cropping(to: pixels), let padded = onWhitePaper(crop) else { return nil }

        // Same settings as the page-level text request.
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true
        guard let observations = try? await request.perform(on: padded) else { return nil }
        let text = observations.compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    /// `crop` centred on a white canvas with a quiet margin around it.
    private static func onWhitePaper(_ crop: CGImage) -> CGImage? {
        let margin = max(minimumQuietMargin, crop.height / 2)
        let width = crop.width + 2 * margin, height = crop.height + 2 * margin
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: sRGB,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        canvas.draw(crop, in: CGRect(x: margin, y: margin, width: crop.width, height: crop.height))
        return canvas.makeImage()
    }
}

/// The writing system most of a string's letters belong to. Coarse on
/// purpose: it only has to notice "мес" in a Latin table. Digits and
/// punctuation aren't letters, so a numeric cell (Western or
/// Arabic-Indic digits) has no script and is always acceptable.
nonisolated enum OCRScript: CaseIterable, Sendable {
    case none, latin, greek, cyrillic, arabic, other

    static func of(_ scalar: Unicode.Scalar) -> OCRScript {
        switch scalar.value {
        case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F: return .latin
        case 0x370...0x3FF: return .greek
        case 0x400...0x52F: return .cyrillic
        case 0x600...0x6FF, 0x750...0x77F: return .arabic
        default: return .other
        }
    }

    /// The script with the most letters; ties go to the earlier case, so
    /// the answer never depends on dictionary order.
    static func dominant(in text: String) -> OCRScript {
        var counts: [OCRScript: Int] = [:]
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            counts[of(scalar), default: 0] += 1
        }
        var best = OCRScript.none, bestCount = 0
        for script in allCases where counts[script, default: 0] > bestCount {
            best = script
            bestCount = counts[script, default: 0]
        }
        return best
    }
}
