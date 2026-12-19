// Shared helpers for the raw-PDF fixture generators
// (gen-pdf-image-fixtures.swift, gen-textasimage.swift).
//
// Why raw PDF: Quartz can't write the encodings that matter here.
// CGContext.draw(mask) emits a full-size base image plus a soft mask, and
// clip(to:mask:) emits an ExtGState soft mask, while the failing
// documents paint words as /ImageMask stencils or as Word's tiny base
// image with an /SMask. So these generators write PDF objects byte by
// byte. That also makes them deterministic: there are no creation dates
// or random document IDs, so regenerating gives identical files.
//
// Words are rasterised with CoreText. Flate streams are Foundation's raw
// deflate wrapped in a zlib header (78 9C) and an Adler-32 trailer, which
// is what /FlateDecode expects.
//
// This file has no top-level code; each generator compiles it alongside
// itself (see regen-fixtures.sh):
//   swiftc -O -o gen PDFFixtureKit.swift gen-textasimage.swift

import Foundation
import CoreText
import CoreGraphics

// MARK: - PDF assembly

/// Minimal PDF writer: numbered objects, optional streams, xref table.
final class PDFWriter {
    private var objects: [[UInt8]] = []

    /// Reserves an object number so other objects can reference it first.
    func reserve() -> Int {
        objects.append([])
        return objects.count
    }

    /// `dict` must end in ">>"; /Length is appended for streams.
    func set(_ number: Int, _ dict: String, stream: [UInt8]? = nil) {
        var body = dict
        if let stream { body = String(dict.dropLast(2)) + "/Length \(stream.count) >>" }
        var bytes = Array("\(number) 0 obj\n\(body)\n".utf8)
        if let stream { bytes += Array("stream\n".utf8) + stream + Array("\nendstream\n".utf8) }
        bytes += Array("endobj\n".utf8)
        objects[number - 1] = bytes
    }

    func add(_ dict: String, stream: [UInt8]? = nil) -> Int {
        let number = reserve()
        set(number, dict, stream: stream)
        return number
    }

    func write(root: Int, to url: URL) {
        var file = Array("%PDF-1.7\n%\u{E2}\u{E3}\u{CF}\u{D3}\n".utf8)
        var offsets: [Int] = []
        for object in objects {
            offsets.append(file.count)
            file += object
        }
        let xref = file.count
        file += Array("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8)
        for offset in offsets { file += Array(String(format: "%010d 00000 n \n", offset).utf8) }
        file += Array("trailer\n<< /Size \(objects.count + 1) /Root \(root) 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8)
        try! Data(file).write(to: url)
        print("wrote \(url.lastPathComponent) (\(file.count) bytes)")
    }
}

/// zlib stream (/FlateDecode) for `bytes`.
func flate(_ bytes: [UInt8]) -> [UInt8] {
    let deflated = try! (Data(bytes) as NSData).compressed(using: .zlib) as Data
    var a: UInt32 = 1, b: UInt32 = 0
    for byte in bytes { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
    let adler = (b << 16) | a
    return [0x78, 0x9C] + [UInt8](deflated)
        + [UInt8(adler >> 24), UInt8((adler >> 16) & 0xFF), UInt8((adler >> 8) & 0xFF), UInt8(adler & 0xFF)]
}

/// A Flate-compressed content stream object.
func contentStream(_ pdf: PDFWriter, _ content: [UInt8]) -> Int {
    pdf.add("<< /Filter /FlateDecode >>", stream: flate(content))
}

/// The one font every fixture uses for its real text: Helvetica, one of
/// the 14 standard fonts, so nothing is embedded. WinAnsi encoding puts
/// the bullet "•" at octal \225.
func helveticaFont(_ pdf: PDFWriter) -> Int {
    pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
}

/// One line of real 11 pt text per entry, top-down from `top`, in the
/// font named /F1 in the page's resources.
func textLines(_ lines: [String], top: CGFloat) -> String {
    lines.enumerated().map { "BT /F1 11 Tf 72 \(top - CGFloat($0.offset) * 18) Td (\($0.element)) Tj ET\n" }.joined()
}

// MARK: - Rasterised words

/// Coverage bitmap of a word (0 = paper, 255 = ink), row 0 at the top,
/// plus its size in points.
struct WordBitmap {
    let width: Int, height: Int
    let coverage: [UInt8]
    let points: CGSize
}

/// Resolution of the word pictures. 200 dpi is about what Word writes
/// for its restricted-font word runs, and OCR reads it reliably.
let wordImageDPI: CGFloat = 200

/// `face` names another font (bold is then ignored); Helvetica otherwise.
func rasterise(_ text: String, size: CGFloat = 11, bold: Bool = false, face: String? = nil) -> WordBitmap {
    let font = CTFontCreateWithName((face ?? (bold ? "Helvetica-Bold" : "Helvetica")) as CFString, size, nil)
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
        kCTFontAttributeName as NSAttributedString.Key: font,
        kCTForegroundColorFromContextAttributeName as NSAttributedString.Key: true,
    ]))
    var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
    let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
    let points = CGSize(width: ceil(textWidth) + 2, height: ceil(ascent + descent) + 2)
    let scale = wordImageDPI / 72
    let width = Int(points.width * scale), height = Int(points.height * scale)
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    context.setFillColor(gray: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.scaleBy(x: scale, y: scale)
    context.setFillColor(gray: 1, alpha: 1)
    context.textPosition = CGPoint(x: 1, y: descent + 1)
    CTLineDraw(line, context)
    let pixels = context.data!.bindMemory(to: UInt8.self, capacity: width * height)
    return WordBitmap(width: width, height: height,
                      coverage: Array(UnsafeBufferPointer(start: pixels, count: width * height)), points: points)
}

/// 1-bit stencil rows for /ImageMask: a 0 bit paints, a 1 bit doesn't.
func stencilBits(_ word: WordBitmap) -> [UInt8] {
    let rowBytes = (word.width + 7) / 8
    var bits = [UInt8](repeating: 0xFF, count: rowBytes * word.height)
    for y in 0..<word.height {
        for x in 0..<word.width where word.coverage[y * word.width + x] >= 128 {
            bits[y * rowBytes + x / 8] &= ~(0x80 >> UInt8(x % 8))
        }
    }
    return bits
}

/// Word's restricted-font pattern: a 2x2 1-bit /Indexed base in one
/// colour (`colour`, 6 hex digits; near-black by default), whose /SMask
/// is the word. Returns the base image's object.
///
/// `maskBitsPerComponent` 8 is what Word writes (an anti-aliased mask).
/// 1 keeps a fixture with hundreds of words small: a 1-bit mask is about
/// a quarter of the size, and PDFImageCensus only looks at the images'
/// dimensions, not their bit depth.
func wordPatternImage(_ pdf: PDFWriter, _ word: WordBitmap, colour: String = "1A1A1A",
                      maskBitsPerComponent: Int = 8) -> Int {
    // A soft mask's 1 bits are opaque, so 1-bit mask rows are the
    // stencil rows inverted.
    let maskData = maskBitsPerComponent == 1 ? stencilBits(word).map { ~$0 } : word.coverage
    let mask = pdf.add("<< /Type /XObject /Subtype /Image /Width \(word.width) /Height \(word.height) "
        + "/ColorSpace /DeviceGray /BitsPerComponent \(maskBitsPerComponent) /Filter /FlateDecode >>",
        stream: flate(maskData))
    return pdf.add("<< /Type /XObject /Subtype /Image /Width 2 /Height 2 "
        + "/ColorSpace [/Indexed /DeviceRGB 1 <\(colour)\(colour)>] /BitsPerComponent 1 /SMask \(mask) 0 R >>",
        stream: [0, 0])
}

// MARK: - Pictures and structure

/// A small RGB picture (a gradient) as a Flate image.
func gradientImage(_ pdf: PDFWriter, width: Int, height: Int) -> Int {
    var pixels = [UInt8](repeating: 0, count: width * height * 3)
    for i in 0..<(width * height) {
        pixels[i * 3] = UInt8(i % width * 255 / width)
        pixels[i * 3 + 1] = UInt8(i / width * 255 / height)
        pixels[i * 3 + 2] = 180
    }
    return pdf.add("<< /Type /XObject /Subtype /Image /Width \(width) /Height \(height) "
        + "/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode >>", stream: flate(pixels))
}

/// Structure tree marking one picture (MCID 0 on `page`) as a /Figure,
/// which is what makes PDFKit put U+FFFC into page.string.
func figureStructure(_ pdf: PDFWriter, page: Int) -> Int {
    let structRoot = pdf.reserve()
    let figure = pdf.add("<< /Type /StructElem /S /Figure /P \(structRoot) 0 R /Pg \(page) 0 R /K 0 /Alt (A picture) >>")
    let parentTree = pdf.add("<< /Nums [0 [\(figure) 0 R]] >>")
    pdf.set(structRoot, "<< /Type /StructTreeRoot /K [\(figure) 0 R] /ParentTree \(parentTree) 0 R /ParentTreeNextKey 1 >>")
    return structRoot
}

/// Object numbers as a PDF reference list: [4, 9] → "4 0 R 9 0 R".
func references(_ objects: [Int]) -> String {
    objects.map { "\($0) 0 R" }.joined(separator: " ")
}
