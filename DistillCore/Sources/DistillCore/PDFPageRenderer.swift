//
//  PDFPageRenderer.swift
//  DistillCore
//
//  Renders a PDF page into a bitmap for Vision OCR. All the knobs live
//  in `PDFRenderSettings`, so trying a different resolution or tone
//  conversion is a one-line change to `PDFRenderSettings.ocr`.
//

import Foundation
import PDFKit
import CoreGraphics

/// How a page is turned into pixels for OCR.
nonisolated struct PDFRenderSettings: Sendable {

    /// What the bitmap handed to Vision looks like.
    enum Tone: Sendable {
        /// 8-bit sRGB, exactly as rendered.
        case rgb
        /// 8-bit grey with light, saturated colours darkened so they keep
        /// contrast (see `PDFPageRenderer.colourAwareGray`).
        case colourAwareGray
        /// 8-bit grey, plain luma turned negative: light text on a dark
        /// page becomes dark text on light paper (see OCRDarkPage).
        /// Plain luma, because colourAwareGray darkens light colours,
        /// which on a dark page takes contrast away (measured: a cover's
        /// cyan date stands 172 grey levels above its navy background in
        /// plain luma, 85 in colourAwareGray).
        case invertedLuma
    }

    /// Pixels per PDF point (1 pt = 1/72 inch, so 3.0 = 216 dpi).
    var scale: CGFloat
    /// Upper bound on either side of the bitmap, so poster-sized pages
    /// don't produce gigantic images. The scale is lowered to fit.
    var maxDimension: CGFloat
    var tone: Tone

    /// The settings PDFConverter's OCR fallback uses.
    ///
    /// - scale 3.0 (216 dpi): Vision's accuracy measured highest at
    ///   210-240 dpi. 180 dpi (the old 2.5) under-resolves small type;
    ///   at 240 dpi and above Vision sometimes dropped most of a dense
    ///   page (12 of 42 runs, against 0 of 30 at 225 dpi or less).
    /// - maxDimension 4000: unchanged; still covers pages up to 1333 pt
    ///   at full scale.
    /// - colourAwareGray: ahead of plain RGB in 14 of 16 scales measured,
    ///   and it never lost a coloured heading that crosses a grey
    ///   watermark (RGB did in 3 of ~26 renders). No thresholding: every
    ///   binarisation tried erased light or coloured text somewhere.
    /// - Tables (macOS 26) were re-measured on these settings because
    ///   Vision's table detection depends on the render. On the failing
    ///   22-page document (9 real tables), 2 runs each: 3.0 grey 6 tables,
    ///   3.0 RGB 6, the old 2.5 RGB 7. The 7th is one Vision never
    ///   proposes at 3.0; no guard rejected it. Every run read the key
    ///   question that RGB sometimes garbles, kept the "55 km" and
    ///   "MCC | Mobile Country Code" rows, and made no false table. Word
    ///   bigram recall: 0.954 grey, 0.954 RGB 3.0, 0.951 RGB 2.5. One
    ///   table fewer didn't outweigh the text gains above, so the settings
    ///   stayed.
    /// - Scans: 55 real pages rasterised at 200 dpi (like a scanner) and
    ///   OCR'd, scored against their true text. Mean word recall per page:
    ///   0.827 grey 3.0, 0.821 RGB 2.5, 0.807 RGB 3.0. RGB 3.0 also lost
    ///   a dense page almost entirely (recall 0.001; grey read 0.96 of it).
    ///   The one known casualty is the harness's tiny 4-line scanned.pdf,
    ///   which loses the first letter of two lines at this setting.
    static let ocr = PDFRenderSettings(scale: 3.0, maxDimension: 4000, tone: .colourAwareGray)
}

nonisolated enum PDFPageRenderer {

    /// The page's size in points as rendered: its media box, turned
    /// landscape for a page rotated 90° or 270°. Vision's normalized
    /// boxes are fractions of this size, so the OCR layout pass uses it
    /// to get back to points.
    ///
    /// page.draw(with:to:) applies the page's /Rotate itself, so the
    /// canvas must already have the rotated shape. (Measured: on an
    /// unswapped portrait canvas, a rotated page loses every word beyond
    /// the portrait width.)
    static func renderedSize(of page: PDFPage) -> CGSize {
        let box = page.bounds(for: .mediaBox)
        let quarterTurned = (page.rotation / 90) % 2 != 0
        return quarterTurned ? CGSize(width: box.height, height: box.width) : box.size
    }

    /// Draws the page's media box on white paper. Returns nil for a
    /// degenerate page or if a bitmap can't be allocated.
    static func render(_ page: PDFPage, settings: PDFRenderSettings = .ocr) -> CGImage? {
        let size = renderedSize(of: page)
        let widthInPoints = size.width, heightInPoints = size.height
        guard widthInPoints > 0, heightInPoints > 0 else { return nil }

        let scale = min(settings.scale, settings.maxDimension / max(widthInPoints, heightInPoints))
        let width = Int((widthInPoints * scale).rounded())
        let height = Int((heightInPoints * scale).rounded())
        guard width > 0, height > 0,
              let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              // RGBX in memory (byte order R, G, B, unused): what
              // colourAwareGray reads.
              let canvas = CGContext(
                  data: nil, width: width, height: height,
                  bitsPerComponent: 8, bytesPerRow: width * 4, space: sRGB,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return nil }

        // Paper first: a new bitmap starts out zeroed (black), and most
        // PDF pages never paint a background of their own.
        canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        canvas.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: canvas)

        switch settings.tone {
        case .rgb:
            return canvas.makeImage()
        case .colourAwareGray:
            return grayImage(from: canvas, level: colourAwareGray)
        case .invertedLuma:
            return grayImage(from: canvas) { red, green, blue in
                255 - UInt8((299 * Int(red) + 587 * Int(green) + 114 * Int(blue)) / 1000)
            }
        }
    }

    /// Converts the RGBX canvas into a one-channel 8-bit grey image,
    /// `level` giving each pixel's grey from its red, green and blue.
    private static func grayImage(from canvas: CGContext,
                                  level: (UInt8, UInt8, UInt8) -> UInt8) -> CGImage? {
        let width = canvas.width, height = canvas.height
        guard let pixels = canvas.data,
              let gray = CGContext(
                  data: nil, width: width, height: height,
                  bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGImageAlphaInfo.none.rawValue
              ),
              let grayPixels = gray.data else { return nil }

        let source = pixels.assumingMemoryBound(to: UInt8.self)
        let destination = grayPixels.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let sourceRow = source + y * canvas.bytesPerRow
            let destinationRow = destination + y * gray.bytesPerRow
            for x in 0..<width {
                destinationRow[x] = level(sourceRow[4 * x], sourceRow[4 * x + 1], sourceRow[4 * x + 2])
            }
        }
        return gray.makeImage()
    }

    /// One pixel's grey level for OCR.
    ///
    /// Plain luma (BT.601: 0.299 R + 0.587 G + 0.114 B) makes light,
    /// saturated colours nearly white: yellow text becomes luma 226 on
    /// white paper and vanishes (measured: yellow lines dropped to
    /// 29-71% recall), and light-blue text crossing a light-grey
    /// watermark merges with it. So when a pixel is light (luma > 128)
    /// AND clearly coloured (max - min channel > 64), it is pulled toward
    /// mid-grey by half its chroma — but never below 96, so dark text on
    /// a saturated fill (navy on cyan) keeps its contrast (without that
    /// floor, navy-on-cyan recall fell to 14%). Neutral greys, white,
    /// and dark colours are plain luma.
    static func colourAwareGray(red: UInt8, green: UInt8, blue: UInt8) -> UInt8 {
        let r = Int(red), g = Int(green), b = Int(blue)
        let luma = (299 * r + 587 * g + 114 * b) / 1000
        let chroma = max(r, g, b) - min(r, g, b)
        guard luma > 128, chroma > 64 else { return UInt8(luma) }
        return UInt8(min(luma, max(96, luma - chroma / 2)))
    }
}
