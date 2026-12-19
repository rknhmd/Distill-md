// Generates the PDF fixtures for v2.2's "words drawn as images" handling:
//
//   wordimages.pdf — every word is a picture; the only real text is a
//     footer and a bullet per line, so the text layer passes the length
//     check but holds no content. Must be OCR'd.
//       p1  /ImageMask stencils (1 bit per pixel)
//       p2  Word's restricted-font pattern: a 2x2 base image whose /SMask
//           carries the word's shape
//       p3  inline images (BI /IM true … ID … EI)
//       p4  p2 plus a /Figure-tagged picture (PDFKit emits U+FFFC)
//       p5  p2's encoding on a /Rotate 90 page whose media box doesn't
//           start at 0,0, with its own lines (see rotatedPageLines)
//   textlayer-guards.pdf — real text that must come out byte-exact:
//       p1  six small stencil icons above a paragraph (more words than
//           stencils, so the census must not send it to OCR)
//       p2  a /Figure-tagged picture above a paragraph (U+FFFC stripped)
//   pdfimages.pdf — image-extraction guards (see makeImagesPDF).
//   ocrtables.pdf — tables on OCR'd pages. Every word is an
//     /ImageMask stencil; the only real text is the page number.
//       p1  a ruled 3-column table with a navy header (white words), a
//           light diagonal watermark, and its caption below — must come
//           out as one Markdown table
//       p2  a "Label: value" form, which Vision reports as a table and
//           the form-label guard must veto
//   ocrlayout.pdf, ocrlayout-double.pdf — paragraph structure on OCR'd
//     pages (see makeOCRLayoutPDF).
//   ocroutline.pdf — numbered sections that only the document's clause
//     outline confirms (see makeOCROutlinePDF).
//   ocrsideways.pdf — scans whose text runs sideways (see
//     makeOCRSidewaysPDF). Must keep every line.
//   pdfhostile.pdf — a text page painting objects with hostile sizes and
//     a self-invoking form (see makeHostilePDF). Must convert, quickly.
//
// Quartz can't write these encodings, so the PDFs are assembled byte by
// byte with the helpers in PDFFixtureKit.swift (PDFWriter, flate,
// rasterise, ...).
// Build and run (regen-fixtures.sh does this):
//   swiftc -O -o gen PDFFixtureKit.swift gen-pdf-image-fixtures.swift
//   ./gen <output-dir>

import Foundation
import CoreText
import CoreGraphics

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

// MARK: - wordimages.pdf

/// Invented, neutral sentences. The harness checks for phrases from them.
let wordImageLines = [
    "The spring meeting moves to the north library.",
    "Bring seed packets and labelled trays for the swap.",
    "Volunteers water the greenhouse every Thursday.",
    "New members are welcome at any session.",
]
/// The rotated page's own lines, right-aligned at 760 pt on the
/// landscape page so every word lies beyond 612 pt: a renderer that
/// forgot to swap width and height (a portrait canvas) loses them all.
let rotatedPageLines = [
    "Plot rents fall due at the autumn fair.",
    "Compost is turned on the first Monday.",
    "Landscape notice board",
]

func makeWordImagesPDF() {
    let pdf = PDFWriter()
    let catalog = pdf.reserve(), pages = pdf.reserve()
    let font = pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    var pageObjects: [Int] = []
    var structRoot: Int?
    // Every page shows the same words, so identical word images are
    // written once and shared (keeps the fixture small).
    var sharedWordImages: [String: Int] = [:]

    enum Encoding { case imageMask, wordPattern, inline }
    let layouts: [(Encoding, figure: Bool, rotated: Bool)] = [
        (.imageMask, false, false), (.wordPattern, false, false), (.inline, false, false),
        (.wordPattern, true, false), (.wordPattern, false, true),
    ]

    for (index, layout) in layouts.enumerated() {
        let pageNumber = index + 1
        let page = pdf.reserve()
        // Display-space size: a rotated page shows landscape.
        let displayHeight: CGFloat = layout.rotated ? 612 : 792
        var content: [UInt8] = []
        func emit(_ s: String) { content += Array(s.utf8) }

        if layout.rotated {
            // MediaBox [100 50 712 842] shown turned 90° clockwise. This
            // matrix maps upright display coordinates (u, v) into user
            // space: x = 712 - v, y = 50 + u.
            emit("q 0 1 -1 0 712 50 cm\n")
        }
        // The real text: a footer, and a WinAnsi bullet (\225) per line.
        emit("BT /F1 9 Tf 260 30 Td (Club notes, page \(pageNumber)) Tj ET\n")

        var xObjects: [String] = []
        var y = displayHeight - 90
        for (lineIndex, line) in (layout.rotated ? rotatedPageLines : wordImageLines).enumerated() {
            let words = line.split(separator: " ").map { (text: $0, bitmap: rasterise(String($0))) }
            let lineWidth = words.map(\.bitmap.points.width).reduce(0, +) + CGFloat(words.count - 1) * 3
            var x = layout.rotated ? 760 - lineWidth : 80
            emit("BT /F1 11 Tf \(x - 20) \(y) Td (\\225) Tj ET\n")
            for (wordIndex, (text, word)) in words.enumerated() {
                let name = "W\(lineIndex)_\(wordIndex)"
                let place = "\(word.points.width) 0 0 \(word.points.height) \(x) \(y - 3) cm"
                switch layout.0 {
                case .imageMask:
                    let image = pdf.add("<< /Type /XObject /Subtype /Image /Width \(word.width) /Height \(word.height) "
                        + "/ImageMask true /BitsPerComponent 1 /Filter /FlateDecode >>", stream: flate(stencilBits(word)))
                    xObjects.append("/\(name) \(image) 0 R")
                    emit("q 0.1 g \(place) /\(name) Do Q\n")
                case .wordPattern:
                    let image = sharedWordImages[String(text)] ?? wordPatternImage(pdf, word)
                    sharedWordImages[String(text)] = image
                    xObjects.append("/\(name) \(image) 0 R")
                    emit("q \(place) /\(name) Do Q\n")
                case .inline:
                    emit("q 0.1 g \(place) BI /W \(word.width) /H \(word.height) /IM true /BPC 1 ID\n")
                    content += stencilBits(word)
                    emit("\nEI Q\n")
                }
                x += word.points.width + 3
            }
            y -= 22
        }

        var structParents = ""
        if layout.figure {
            let picture = gradientImage(pdf, width: 60, height: 40)
            xObjects.append("/Pic \(picture) 0 R")
            emit("/Figure << /MCID 0 >> BDC q 180 0 0 120 200 300 cm /Pic Do Q EMC\n")
            structParents = " /StructParents 0"
            structRoot = figureStructure(pdf, page: page)
        }
        if layout.rotated { emit("Q\n") }

        let mediaBox = layout.rotated ? "[100 50 712 842] /Rotate 90" : "[0 0 612 792]"
        let contents = contentStream(pdf, content)
        pdf.set(page, "<< /Type /Page /Parent \(pages) 0 R /MediaBox \(mediaBox) "
            + "/Resources << /Font << /F1 \(font) 0 R >> /XObject << \(xObjects.joined(separator: " ")) >> >> "
            + "/Contents \(contents) 0 R\(structParents) >>")
        pageObjects.append(page)
    }

    pdf.set(pages, "<< /Type /Pages /Kids [\(pageObjects.map { "\($0) 0 R" }.joined(separator: " "))] /Count \(pageObjects.count) >>")
    pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R /MarkInfo << /Marked true >> /StructTreeRoot \(structRoot!) 0 R >>")
    pdf.write(root: catalog, to: outDir.appendingPathComponent("wordimages.pdf"))
}

// MARK: - textlayer-guards.pdf

let iconPageLines = [
    "Recycling guide for the shared kitchen",
    "Rinse jars and tins before they go in the blue crate.",
    "Paper and card belong in the green crate by the door.",
    "Food scraps go in the small caddy under the sink.",
    "Batteries are collected at the front desk on Fridays.",
]
let figurePageLines = [
    "Floor plan of the community hall",
    "The main room seats forty people at round tables.",
    "A small kitchen opens onto the garden at the back.",
    "Storage for chairs and trestles is beside the stage.",
]

func makeTextLayerGuardsPDF() {
    let pdf = PDFWriter()
    let catalog = pdf.reserve(), pages = pdf.reserve()
    let font = pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")

    // p1: six 40x40 stencil "icons" (filled discs), each 24 pt — small
    // enough to count as glyph runs — above 49 words of real text.
    let disc = WordBitmap(width: 40, height: 40, coverage: (0..<1600).map { i in
        let dx = i % 40 - 20, dy = i / 40 - 20
        return dx * dx + dy * dy <= 361 ? 255 : 0
    }, points: CGSize(width: 24, height: 24))
    let icon = pdf.add("<< /Type /XObject /Subtype /Image /Width 40 /Height 40 /ImageMask true "
        + "/BitsPerComponent 1 /Filter /FlateDecode >>", stream: flate(stencilBits(disc)))
    var iconContent = ""
    for i in 0..<6 { iconContent += "q 0.2 g 24 0 0 24 \(72 + i * 40) 700 cm /Icon Do Q\n" }
    iconContent += textLines(iconPageLines, top: 660)
    let page1 = pdf.reserve()
    pdf.set(page1, "<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 612 792] "
        + "/Resources << /Font << /F1 \(font) 0 R >> /XObject << /Icon \(icon) 0 R >> >> "
        + "/Contents \(contentStream(pdf, Array(iconContent.utf8))) 0 R >>")

    // p2: a /Figure-tagged picture at the top, then the text.
    let picture = gradientImage(pdf, width: 60, height: 40)
    let figureContent = "/Figure << /MCID 0 >> BDC q 180 0 0 120 72 640 cm /Pic Do Q EMC\n"
        + textLines(figurePageLines, top: 600)
    let page2 = pdf.reserve()
    pdf.set(page2, "<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 612 792] "
        + "/Resources << /Font << /F1 \(font) 0 R >> /XObject << /Pic \(picture) 0 R >> >> "
        + "/Contents \(contentStream(pdf, Array(figureContent.utf8))) 0 R /StructParents 0 >>")
    let structRoot = figureStructure(pdf, page: page2)

    pdf.set(pages, "<< /Type /Pages /Kids [\(page1) 0 R \(page2) 0 R] /Count 2 >>")
    pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R /MarkInfo << /Marked true >> /StructTreeRoot \(structRoot) 0 R >>")
    pdf.write(root: catalog, to: outDir.appendingPathComponent("textlayer-guards.pdf"))
}

// MARK: - pdfimages.pdf

/// Image extraction guards. Every image is 16x16 unless noted.
///   Bg     RGB, painted full-page inside /Artifact on both pages → skipped
///   Logo   RGB (200,100,40) + /SMask with /Matte [0 0 0]; left half
///          opaque, right half alpha 128 → kept, un-premultiplied
///   Gray   DeviceGray + /SMask (no matte), half transparent → kept
///   Ghost  RGB + all-zero /SMask (paints nothing) → skipped
///   Odd    RGB + 8x8 /SMask (size mismatch) → skipped
///   Both   RGB, painted once as /Artifact and once as content → kept
///   Word   Word's stencil pattern → skipped
/// Expected: 3 assets, 3 links (2.1.1 gave 6 assets, 7 links).
func makeImagesPDF() {
    let pdf = PDFWriter()
    let catalog = pdf.reserve(), pages = pdf.reserve()
    let font = pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")

    func solidRGB(_ r: UInt8, _ g: UInt8, _ b: UInt8, smask: Int? = nil, size: Int = 16) -> Int {
        let pixels = (0..<(size * size)).flatMap { _ in [r, g, b] }
        let maskEntry = smask.map { " /SMask \($0) 0 R" } ?? ""
        return pdf.add("<< /Type /XObject /Subtype /Image /Width \(size) /Height \(size) /ColorSpace /DeviceRGB "
            + "/BitsPerComponent 8 /Filter /FlateDecode\(maskEntry) >>", stream: flate(pixels))
    }
    func softMask(size: Int = 16, matte: String = "", alpha: (Int) -> UInt8) -> Int {
        let values = (0..<(size * size)).map { alpha($0 % size) }
        return pdf.add("<< /Type /XObject /Subtype /Image /Width \(size) /Height \(size) /ColorSpace /DeviceGray "
            + "/BitsPerComponent 8 /Filter /FlateDecode\(matte) >>", stream: flate(values))
    }

    let background = gradientImage(pdf, width: 32, height: 32)
    // Logo: stored colour is pre-blended with black: c' = c * alpha / 255.
    let logoAlpha: (Int) -> UInt8 = { $0 < 8 ? 255 : 128 }
    let logoMask = softMask(matte: " /Matte [0 0 0]", alpha: logoAlpha)
    let logoPixels = (0..<256).flatMap { i -> [UInt8] in
        let a = Int(logoAlpha(i % 16))
        return [200, 100, 40].map { UInt8(($0 * a + 127) / 255) }
    }
    let logo = pdf.add("<< /Type /XObject /Subtype /Image /Width 16 /Height 16 /ColorSpace /DeviceRGB "
        + "/BitsPerComponent 8 /Filter /FlateDecode /SMask \(logoMask) 0 R >>", stream: flate(logoPixels))
    let grayMask = softMask { $0 < 8 ? 255 : 0 }
    let gray = pdf.add("<< /Type /XObject /Subtype /Image /Width 16 /Height 16 /ColorSpace /DeviceGray "
        + "/BitsPerComponent 8 /Filter /FlateDecode /SMask \(grayMask) 0 R >>",
        stream: flate([UInt8](repeating: 90, count: 256)))
    let ghost = solidRGB(10, 120, 10, smask: softMask { _ in 0 })
    let odd = solidRGB(10, 10, 120, smask: softMask(size: 8) { _ in 200 })
    let both = solidRGB(120, 10, 120)
    let word = wordPatternImage(pdf, rasterise("Notice"))

    let fonts = "/Font << /F1 \(font) 0 R >>"
    let page1Resources = fonts + " /XObject << /Bg \(background) 0 R /Logo \(logo) 0 R /Gray \(gray) 0 R "
        + "/Ghost \(ghost) 0 R /Odd \(odd) 0 R /Both \(both) 0 R /Word \(word) 0 R >>"
    let page2Resources = fonts + " /XObject << /Bg \(background) 0 R >>"
    let backgroundPaint = "/Artifact BMC q 612 0 0 792 0 0 cm /Bg Do Q EMC\n"
    let page1Content = backgroundPaint
        + "/Artifact << /Type /Pagination >> BDC q 40 0 0 40 500 40 cm /Both Do Q EMC\n"
        + "q 80 0 0 80 72 600 cm /Logo Do Q\n"
        + "q 80 0 0 80 172 600 cm /Gray Do Q\n"
        + "q 80 0 0 80 272 600 cm /Ghost Do Q\n"
        + "q 80 0 0 80 372 600 cm /Odd Do Q\n"
        + "q 80 0 0 80 472 600 cm /Both Do Q\n"
        + "q 60 0 0 16 72 560 cm /Word Do Q\n"
        + textLines(["Image extraction fixture, first page."], top: 500)
    let page2Content = backgroundPaint + textLines(["Image extraction fixture, second page."], top: 500)

    var pageObjects: [Int] = []
    for (content, resources) in [(page1Content, page1Resources), (page2Content, page2Resources)] {
        let page = pdf.reserve()
        pdf.set(page, "<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 612 792] /Resources << \(resources) >> "
            + "/Contents \(contentStream(pdf, Array(content.utf8))) 0 R >>")
        pageObjects.append(page)
    }
    pdf.set(pages, "<< /Type /Pages /Kids [\(pageObjects.map { "\($0) 0 R" }.joined(separator: " "))] /Count 2 >>")
    pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R >>")
    pdf.write(root: catalog, to: outDir.appendingPathComponent("pdfimages.pdf"))
}

// MARK: - ocrtables.pdf

/// Page 1's table, header first. Invented, neutral content; the harness
/// checks its structure and a few cells, never exact OCR bytes.
let deviceClassRows = [
    ["Device class", "Maximum power (dBm)", "Typical use"],
    ["Class A", "23", "Handheld terminals"],
    ["Class B", "30", "Portable repeaters"],
    ["Class C", "36", "Fixed outdoor stations"],
    ["Class D", "40", "Temporary event coverage"],
]
/// Page 2's form: labels ending in ":" beside their values.
let loanFormFields = [
    ("Applicant name:", "Jordan Example"),
    ("Department:", "Civil Engineering"),
    ("Student number:", "202312345"),
    ("Equipment requested:", "Portable spectrum analyser"),
    ("Loan start date:", "3 March 2027"),
    ("Loan end date:", "17 March 2027"),
    ("Supervisor:", "Dr. Sam Placeholder"),
    ("Purpose of loan:", "Field measurements for a final-year project"),
]

/// A page whose words are /ImageMask stencils, built up in drawing order.
struct StencilPage {
    let pdf: PDFWriter
    var content = ""
    var xObjects: [String] = []

    /// Paints `text` one stencil per word, starting at `x`, with the words'
    /// top `top` points below the page's top edge. `fill` is a PDF colour
    /// operator ("0.1 g", "1 g", …).
    mutating func words(_ text: String, x: CGFloat, top: CGFloat, size: CGFloat = 11,
                        bold: Bool = false, fill: String = "0.1 g") {
        var x = x
        for word in text.split(separator: " ") {
            let bitmap = rasterise(String(word), size: size, bold: bold)
            let name = stencil(bitmap)
            let y = 792 - top - bitmap.points.height
            content += "q \(fill) \(bitmap.points.width) 0 0 \(bitmap.points.height) \(x) \(y) cm /\(name) Do Q\n"
            x += bitmap.points.width + size * 0.28
        }
    }

    /// One big stencil turned 45°, drawn under everything that follows.
    mutating func watermark(_ text: String, size: CGFloat, at origin: CGPoint, fill: String) {
        let bitmap = rasterise(text, size: size, bold: true)
        let name = stencil(bitmap)
        content += "q \(fill) 0.7071 0.7071 -0.7071 0.7071 \(origin.x) \(origin.y) cm "
            + "\(bitmap.points.width) 0 0 \(bitmap.points.height) 0 0 cm /\(name) Do Q\n"
    }

    private mutating func stencil(_ bitmap: WordBitmap) -> String {
        let name = "S\(xObjects.count)"
        let image = pdf.add("<< /Type /XObject /Subtype /Image /Width \(bitmap.width) /Height \(bitmap.height) "
            + "/ImageMask true /BitsPerComponent 1 /Filter /FlateDecode >>", stream: flate(stencilBits(bitmap)))
        xObjects.append("/\(name) \(image) 0 R")
        return name
    }
}

func makeOCRTablesPDF() {
    let pdf = PDFWriter()
    let catalog = pdf.reserve(), pages = pdf.reserve()
    let font = pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    var pageObjects: [Int] = []

    func addPage(_ page: StencilPage, number: Int) {
        // The page number is the page's only real text: 2 characters, so
        // the page takes the OCR path.
        let content = page.content + "BT /F1 9 Tf 300 30 Td (\(number)) Tj ET\n"
        let object = pdf.reserve()
        pdf.set(object, "<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 612 792] "
            + "/Resources << /Font << /F1 \(font) 0 R >> /XObject << \(page.xObjects.joined(separator: " ")) >> >> "
            + "/Contents \(contentStream(pdf, Array(content.utf8))) 0 R >>")
        pageObjects.append(object)
    }

    // p1: heading, a sentence, the ruled table, the caption below it.
    var table = StencilPage(pdf: pdf)
    table.watermark("Draft for Comment", size: 60, at: CGPoint(x: 120, y: 200), fill: "0.85 g")
    table.words("3.2 Device classes", x: 54, top: 60, size: 13, bold: true)
    table.words("The permitted transmit power depends on the device class as listed below.", x: 54, top: 85)
    let columns: [CGFloat] = [72, 200, 360, 540]
    let rowHeight: CGFloat = 24, tableTop: CGFloat = 115
    let tableBottom = tableTop + rowHeight * CGFloat(deviceClassRows.count)
    table.content += "0.05 0.1 0.35 rg \(columns[0]) \(792 - tableTop - rowHeight) \(columns[3] - columns[0]) \(rowHeight) re f\n"
    for (rowIndex, row) in deviceClassRows.enumerated() {
        for (column, cell) in row.enumerated() {
            table.words(cell, x: columns[column] + 8, top: tableTop + CGFloat(rowIndex) * rowHeight + 5,
                        bold: rowIndex == 0, fill: rowIndex == 0 ? "1 g" : "0.1 g")
        }
    }
    table.content += "0 G 0.75 w\n"
    for rule in 0...deviceClassRows.count {
        let y = 792 - tableTop - CGFloat(rule) * rowHeight
        table.content += "\(columns[0]) \(y) m \(columns[3]) \(y) l S\n"
    }
    for x in columns {
        table.content += "\(x) \(792 - tableTop) m \(x) \(792 - tableBottom) l S\n"
    }
    table.words("Table 3: Device classes and power limits", x: 220, top: tableBottom + 8, size: 10)
    addPage(table, number: 12)

    // p2: the form, each value on a ruled line.
    var form = StencilPage(pdf: pdf)
    form.words("Application for Equipment Loan", x: 72, top: 60, size: 16, bold: true)
    var top: CGFloat = 110
    form.content += "0 G 0.5 w\n"
    for (label, value) in loanFormFields {
        form.words(label, x: 72, top: top, bold: true)
        form.words(value, x: 250, top: top)
        form.content += "245 \(792 - top - 15) m 540 \(792 - top - 15) l S\n"
        top += 30
    }
    addPage(form, number: 13)

    pdf.set(pages, "<< /Type /Pages /Kids [\(pageObjects.map { "\($0) 0 R" }.joined(separator: " "))] /Count \(pageObjects.count) >>")
    pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R >>")
    pdf.write(root: catalog, to: outDir.appendingPathComponent("ocrtables.pdf"))
}

// MARK: - ocrlayout.pdf and ocrlayout-double.pdf

// Paragraph structure on OCR'd pages (OCRLayout). Each page is one 8-bit
// grey "scan" at 150 dpi; the only real text is the page number, so every
// page takes the OCR path. Ported from the layout experiment's fixture
// (same positions, fonts and line counts), but written by PDFWriter so
// the bytes are deterministic. All content is invented and neutral (a
// community tool library's borrowing policy). Contents:
//   p1  bold numbered headings, a justified 3-line paragraph, hanging
//       definition labels "2-1".."2-3" set 35 pt left of their text (so
//       Vision reports them as separate lines)
//   p2  a 3-level list ("-" Option, "•", letter-"o" bullets at x = 70,
//       100, 130), and hanging-indent questions "1-", "2-"
//   p3  "3-1" heading, numbered clauses whose first line ends in the
//       compound "short-" (+ "loan" on the next line)
//   every page: a running footer and a light-grey 45° watermark
// The double-spaced variant sets every paragraph with 12 pt of extra
// leading (wrapped lines about 2.2 body lines apart) and a longer
// introduction, so the adaptive paragraph pitch has wrapped lines to
// learn from.

let scanDPI: CGFloat = 150

/// Helvetica text with a paragraph style: `leading` extra points between
/// lines, optionally justified.
func styledText(_ text: String, size: CGFloat, bold: Bool, grey: CGFloat = 0,
                justified: Bool = false, leading: CGFloat) -> NSAttributedString {
    let font = CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
    var alignment: CTTextAlignment = justified ? .justified : .left
    var spacing = leading
    let style = withUnsafePointer(to: &alignment) { alignmentPointer in
        withUnsafePointer(to: &spacing) { spacingPointer in
            let settings = [
                CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size,
                                        value: alignmentPointer),
                CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: MemoryLayout<CGFloat>.size,
                                        value: spacingPointer),
            ]
            return CTParagraphStyleCreate(settings, settings.count)
        }
    }
    return NSAttributedString(string: text, attributes: [
        kCTFontAttributeName as NSAttributedString.Key: font,
        kCTParagraphStyleAttributeName as NSAttributedString.Key: style,
        kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: grey, alpha: 1),
    ])
}

/// Draws into a page-sized context (points, bottom-left origin) using a
/// top-down "top" coordinate, like the layout experiment's generator.
struct ScanPainter {
    let context: CGContext
    let leading: CGFloat

    /// A paragraph whose box's top edge is `top` points below the page top.
    func text(_ string: String, x: CGFloat, top: CGFloat, width: CGFloat, size: CGFloat = 11,
              bold: Bool = false, justified: Bool = false) {
        let framesetter = CTFramesetterCreateWithAttributedString(
            styledText(string, size: size, bold: bold, justified: justified, leading: leading))
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(), nil,
                                                               CGSize(width: width, height: 2000), nil)
        let rect = CGRect(x: x, y: 792 - top - fit.height, width: width, height: fit.height + 1)
        CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(), CGPath(rect: rect, transform: nil), nil), context)
    }

    func watermark(_ string: String) {
        context.saveGState()
        context.translateBy(x: 306, y: 396)
        context.rotate(by: .pi / 4)
        let line = CTLineCreateWithAttributedString(styledText(string, size: 64, bold: true, grey: 0.86, leading: 0))
        context.textPosition = CGPoint(x: -CTLineGetTypographicBounds(line, nil, nil, nil) / 2, y: -20)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}

/// One page rendered to 8-bit grey pixels (row 0 at the top), with the
/// watermark and running footer every page carries.
func scannedPage(leading: CGFloat, _ draw: (ScanPainter) -> Void) -> (width: Int, height: Int, pixels: [UInt8]) {
    let scale = scanDPI / 72
    let width = Int(612 * scale), height = Int(792 * scale)
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.scaleBy(x: scale, y: scale)
    let painter = ScanPainter(context: context, leading: leading)
    painter.watermark("INTERNAL DISCUSSION")
    draw(painter)
    painter.text("Draft for internal discussion", x: 50, top: 742, width: 300, size: 9)
    let pixels = context.data!.bindMemory(to: UInt8.self, capacity: width * height)
    return (width, height, Array(UnsafeBufferPointer(start: pixels, count: width * height)))
}

/// 8-bit grey rows packed to 4 bits per pixel (16 levels is plenty of
/// anti-aliasing for OCR, and halves the fixture's size). Each row is
/// padded to a whole byte, as PDF requires.
func fourBit(_ pixels: [UInt8], width: Int) -> [UInt8] {
    let rowBytes = (width + 1) / 2
    let height = pixels.count / width
    var packed = [UInt8](repeating: 0, count: rowBytes * height)
    for y in 0..<height {
        for x in 0..<width {
            let level = pixels[y * width + x] >> 4
            packed[y * rowBytes + x / 2] |= x % 2 == 0 ? level << 4 : level
        }
    }
    return packed
}

let layoutIntro = "This policy describes the borrowing and safety rules for members who use the tool library in the old hall. It sets out the conditions agreed by the committee to keep loans fair, make good use of the shared stock, and protect the volunteers who work in and around the store room each week."
let layoutDefinitions = [
    ("2-1", "Lending Period: The number of days a member may keep a borrowed tool, counted from collection, including weekends, holidays and any days on which the store stays closed."),
    ("2-2", "Store Room: A locked room at the back of the hall where every tool is kept between loans and checked by a volunteer before it goes out again."),
    ("2-3", "Self-service Locker: A steel cabinet beside the main entrance that holds reserved tools for members to collect after hours."),
]

func makeOCRLayoutPDF(name: String, doubleSpaced: Bool) {
    let leading: CGFloat = doubleSpaced ? 12 : 4
    let scans = [
        scannedPage(leading: leading) { page in
            page.text("1. Introduction", x: 50, top: 72, width: 300, size: 12, bold: true)
            page.text(doubleSpaced ? layoutIntro + " " + layoutIntro : layoutIntro,
                      x: 70, top: 100, width: 492, justified: true)
            // Further down in the double-spaced variant, after its longer intro.
            let definitionsTop: CGFloat = doubleSpaced ? 330 : 190
            let step: CGFloat = doubleSpaced ? 110 : 60
            page.text("2. Definitions", x: 50, top: definitionsTop, width: 300, size: 12, bold: true)
            for (index, (label, text)) in layoutDefinitions.enumerated() {
                let top = definitionsTop + 30 + CGFloat(index) * step
                page.text(label, x: 60, top: top, width: 30)
                page.text(text, x: 95, top: top, width: 467, justified: true)
            }
        },
        scannedPage(leading: leading) { page in
            page.text("3. Membership", x: 50, top: 72, width: 300, size: 12, bold: true)
            page.text("-", x: 70, top: 100, width: 10)
            page.text("Option 1:", x: 85, top: 100, width: 200, bold: true)
            page.text("•", x: 100, top: 124, width: 10)
            page.text("Membership is open to the following groups of people, on proof of their address:",
                      x: 115, top: 124, width: 447)
            page.text("o", x: 130, top: 148, width: 10)
            page.text("Residents of the four streets around the hall who have lived there for at least three full months.",
                      x: 145, top: 148, width: 417)
            page.text("o", x: 130, top: 186, width: 10)
            page.text("Staff and pupils of the primary school on Mill Lane.", x: 145, top: 186, width: 417)
            page.text("-", x: 70, top: 214, width: 10)
            page.text("Option 2:", x: 85, top: 214, width: 200, bold: true)
            page.text("•", x: 100, top: 238, width: 10)
            page.text("Anyone over sixteen may join for a small yearly fee.", x: 115, top: 238, width: 447)
            page.text("Questions for our members", x: 60, top: 280, width: 300, bold: true)
            page.text("1-", x: 70, top: 306, width: 20)
            page.text("Do you think the loan periods above are long enough, including the shorter limits set for powered garden equipment?",
                      x: 92, top: 306, width: 470)
            page.text("2-", x: 70, top: 350, width: 20)
            page.text("What are your views on a deposit for expensive tools, and should it be waived for members on low or irregular incomes?",
                      x: 92, top: 350, width: 470)
        },
        scannedPage(leading: leading) { page in
            page.text("3-1 Late Returns and Fines", x: 60, top: 72, width: 300, bold: true)
            page.text("3-1-1 The committee sends a reminder by email two days before a loan ends, and a second reminder by post once a tool is more than a week overdue and still not returned.",
                      x: 70, top: 100, width: 492, justified: true)
            page.text("3-1-2 The fines charged on overdue tools are twenty pence a day for drills, saws and other short-loan items and ten pence a day for ladders and other long-loan items.",
                      x: 70, top: 150, width: 492, justified: true)
        },
    ]

    // The double-spaced variant needs only its first page: the adaptive
    // pitch is learned from that page's 7 certainly-wrapped line pairs.
    writeScannedPDF(doubleSpaced ? Array(scans.prefix(1)) : scans, name: name)
}

/// A PDF of 4-bit grey scans, one per page, each with its page number as
/// the page's only real text (so every page is OCR'd).
func writeScannedPDF(_ scans: [(width: Int, height: Int, pixels: [UInt8])], name: String) {
    let pdf = PDFWriter()
    let catalog = pdf.reserve(), pages = pdf.reserve()
    let font = pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    var pageObjects: [Int] = []
    for (index, scan) in scans.enumerated() {
        let image = pdf.add("<< /Type /XObject /Subtype /Image /Width \(scan.width) /Height \(scan.height) "
            + "/ColorSpace /DeviceGray /BitsPerComponent 4 /Filter /FlateDecode >>", stream: flate(fourBit(scan.pixels, width: scan.width)))
        // The page's only real text: its number, so the page is OCR'd.
        let content = "q 612 0 0 792 0 0 cm /Scan Do Q\nBT /F1 10 Tf 303 30 Td (\(index + 1)) Tj ET\n"
        let page = pdf.reserve()
        pdf.set(page, "<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 612 792] "
            + "/Resources << /Font << /F1 \(font) 0 R >> /XObject << /Scan \(image) 0 R >> >> "
            + "/Contents \(contentStream(pdf, Array(content.utf8))) 0 R >>")
        pageObjects.append(page)
    }
    pdf.set(pages, "<< /Type /Pages /Kids [\(pageObjects.map { "\($0) 0 R" }.joined(separator: " "))] /Count \(pageObjects.count) >>")
    pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R >>")
    pdf.write(root: catalog, to: outDir.appendingPathComponent(name))
}

// MARK: - ocroutline.pdf

// Numbered sections that only the document's clause outline confirms
// (OCRDocumentOutline): one scanned page, laid out like ocrlayout.pdf,
// with every title in bold at body-ish size.
//   "1- Overview"         numbered "1-" (no period) and no sub-clause of
//                         its own: a heading as the sibling of "2-"
//   "2- Borrowing Rules"  confirmed by its first sub-clause "2-1"
//   "2-1 Each member..."  a clause: stays a paragraph
//   "2-2 Opening Hours and Holiday Closures of the Store Room Behind
//    the Hall"            13 words, over 60% of the text width: past the
//                         plain heading gates, a heading because "2-2-1"
//                         follows
//   "3- 24 Hour Lockers"  a title that starts with a digit, confirmed by
//                         its "3-1"
//   "(a) ...?" / "(b) ..." a question part ending in "?" a few points
//                         short of the margin, the next part one line
//                         below: two items, not one
// 2.2.0 got only the clause and the "2-" heading's neighbours right.
func makeOCROutlinePDF() {
    let scan = scannedPage(leading: 4) { page in
        page.text("1- Overview", x: 50, top: 72, width: 300, size: 12, bold: true)
        page.text("This note explains how members borrow tools from the library, how long each loan may last, and when the store room is open. It replaces the older notice pinned beside the entrance and applies to every loan made after the spring meeting of the committee.",
                  x: 70, top: 100, width: 492, justified: true)
        page.text("2- Borrowing Rules", x: 50, top: 175, width: 300, size: 12, bold: true)
        page.text("2-1", x: 60, top: 203, width: 30)
        page.text("Each member may borrow up to three tools at a time for a period of seven days, and a loan may be renewed once if no other member has reserved the same tool.",
                  x: 95, top: 203, width: 467, justified: true)
        page.text("2-2", x: 60, top: 258, width: 30)
        page.text("Opening Hours and Holiday Closures of the Store Room Behind the Hall", x: 95, top: 258, width: 467, bold: true)
        page.text("2-2-1", x: 60, top: 286, width: 34)
        page.text("The store room opens on Tuesday and Thursday evenings and on Saturday mornings, and it stays closed on public holidays and during the last two weeks of the year.",
                  x: 95, top: 286, width: 467, justified: true)
        page.text("3- 24 Hour Lockers", x: 50, top: 345, width: 300, size: 12, bold: true)
        page.text("3-1", x: 60, top: 373, width: 30)
        page.text("Reserved tools can be collected at any hour from the steel lockers beside the main entrance, using the code sent to the member by email on the day before.",
                  x: 95, top: 373, width: 467, justified: true)
        page.text("(a) Should the store also open on Sunday mornings for members who work long hours in the week?",
                  x: 70, top: 430, width: 492)
        page.text("(b) Would you volunteer for one of the new Sunday shifts if they were added next year?",
                  x: 70, top: 448, width: 492)
    }
    writeScannedPDF([scan], name: "ocroutline.pdf")
}

// MARK: - ocrsideways.pdf

// Sideways scans (OCRPageOrientation). Vision reads sideways text, but
// reports tall, thin boxes; before the orientation step the layout pass
// dropped every line longer than a quarter of the page as a "diagonal
// watermark", and these pages came out empty. Contents:
//   p1  a landscape scan stored sideways on a portrait page, no /Rotate
//       (ordinary scanner output): the text reads bottom to top
//   p2  an upright portrait scan given /Rotate 90: displayed, the text
//       reads top to bottom
// Each page: a title, a paragraph wrapped over at least 3 full lines
// (the harness checks it is joined; that needs the page turned upright,
// and 3 full lines for the layout pass to find the right margin), a
// closing line, and a real-text page number so the page is OCR'd.

let sidewaysPages: [(title: String, paragraph: String, closing: String)] = [
    ("Harbour Survey Notes",
     "The survey team walked the eastern pier at low tide and recorded the condition of every mooring ring, ladder and lamp post along the quay. Most fittings were sound, but several rings near the old crane had worn thin and should be replaced before the winter storms arrive. The wooden steps by the ferry slip are slippery with weed and need scrubbing, and two lamp posts lean towards the water. A full list of repairs, with a rough cost for each, will be sent to the harbour office before the end of the month.",
     "Next visit: early spring"),
    ("Orchard Planting Plan",
     "Twelve young apple trees will be planted along the southern fence, spaced four metres apart so that each crown has room to spread. The ground will be cleared of brambles first, and every tree will be staked and watered weekly through its first dry summer.",
     "Planting day: late autumn"),
]

/// One 8-bit grey "scan" of a 612 x 792 pt portrait page. With
/// `sideways`, the content is laid out on a landscape 792 x 612 page and
/// turned a quarter turn counter-clockwise onto the portrait sheet, so it
/// reads bottom to top.
func sidewaysScan(_ content: (title: String, paragraph: String, closing: String), sideways: Bool)
    -> (width: Int, height: Int, pixels: [UInt8]) {
    let scale = scanDPI / 72
    let width = Int(612 * scale), height = Int(792 * scale)
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.scaleBy(x: scale, y: scale)
    // The layout page's size, and (for the sideways page) the turn that
    // maps landscape point (x, y) to portrait point (612 - y, x).
    let pageWidth: CGFloat = sideways ? 792 : 612, pageHeight: CGFloat = sideways ? 612 : 792
    if sideways {
        context.translateBy(x: 612, y: 0)
        context.rotate(by: .pi / 2)
    }
    func text(_ string: String, top: CGFloat, size: CGFloat, bold: Bool = false) {
        let framesetter = CTFramesetterCreateWithAttributedString(
            styledText(string, size: size, bold: bold, leading: 4))
        let boxWidth = pageWidth - 144
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(), nil,
                                                               CGSize(width: boxWidth, height: 2000), nil)
        let rect = CGRect(x: 72, y: pageHeight - top - fit.height, width: boxWidth, height: fit.height + 1)
        CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(), CGPath(rect: rect, transform: nil), nil), context)
    }
    text(content.title, top: 72, size: 16, bold: true)
    text(content.paragraph, top: 110, size: 11)
    text(content.closing, top: 260, size: 11)
    let pixels = context.data!.bindMemory(to: UInt8.self, capacity: width * height)
    return (width, height, Array(UnsafeBufferPointer(start: pixels, count: width * height)))
}

func makeOCRSidewaysPDF() {
    let pdf = PDFWriter()
    let catalog = pdf.reserve(), pages = pdf.reserve()
    let font = helveticaFont(pdf)
    var pageObjects: [Int] = []
    for (index, content) in sidewaysPages.enumerated() {
        let sideways = index == 0
        let scan = sidewaysScan(content, sideways: sideways)
        let image = pdf.add("<< /Type /XObject /Subtype /Image /Width \(scan.width) /Height \(scan.height) "
            + "/ColorSpace /DeviceGray /BitsPerComponent 4 /Filter /FlateDecode >>",
            stream: flate(fourBit(scan.pixels, width: scan.width)))
        let content = "q 612 0 0 792 0 0 cm /Scan Do Q\nBT /F1 10 Tf 303 30 Td (\(index + 1)) Tj ET\n"
        let page = pdf.reserve()
        pdf.set(page, "<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 612 792] \(sideways ? "" : "/Rotate 90 ")"
            + "/Resources << /Font << /F1 \(font) 0 R >> /XObject << /Scan \(image) 0 R >> >> "
            + "/Contents \(contentStream(pdf, Array(content.utf8))) 0 R >>")
        pageObjects.append(page)
    }
    pdf.set(pages, "<< /Type /Pages /Kids [\(references(pageObjects))] /Count \(pageObjects.count) >>")
    pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R >>")
    pdf.write(root: catalog, to: outDir.appendingPathComponent("ocrsideways.pdf"))
}

// MARK: - pdfhostile.pdf

// One ordinary text page whose content also paints objects a hostile
// file could carry. Every text page goes through PDFImageCensus, so
// before the fix the first two crashed the whole conversion (Swift traps
// on integer overflow), and the third made the census re-scan a form
// into itself. The page must convert with its text, with or without
// image extraction, and extract no image.
//   /Huge      an RGB image claiming 2^32 x 2^32 pixels (4 bytes of data)
//   /Masked    a 2x2 image whose /SMask claims 2^32 x 2^32 pixels
//   /Loop      a Form XObject that paints itself
func makeHostilePDF() {
    let pdf = PDFWriter()
    let catalog = pdf.reserve(), pages = pdf.reserve()
    let font = helveticaFont(pdf)
    let huge = pdf.add("<< /Type /XObject /Subtype /Image /Width 4294967296 /Height 4294967296 "
        + "/ColorSpace /DeviceRGB /BitsPerComponent 8 >>", stream: [0, 0, 0, 0])
    let hugeMask = pdf.add("<< /Type /XObject /Subtype /Image /Width 4294967296 /Height 4294967296 "
        + "/ColorSpace /DeviceGray /BitsPerComponent 8 >>", stream: [255, 255, 255, 255])
    let masked = pdf.add("<< /Type /XObject /Subtype /Image /Width 2 /Height 2 /ColorSpace /DeviceRGB "
        + "/BitsPerComponent 8 /SMask \(hugeMask) 0 R >>", stream: [UInt8](repeating: 90, count: 12))
    let loop = pdf.reserve()
    let loopContent = Array("q 0.5 0 0 0.5 10 10 cm /Loop Do Q\n".utf8)
    pdf.set(loop, "<< /Type /XObject /Subtype /Form /BBox [0 0 100 100] "
        + "/Resources << /XObject << /Loop \(loop) 0 R >> >> >>", stream: loopContent)

    let text = textLines([
        "This page paints three hostile objects next to its text.",
        "A converter must keep these two lines and never crash.",
    ], top: 700)
    let content = "q 100 0 0 100 72 500 cm /Huge Do Q\nq 20 0 0 20 72 470 cm /Masked Do Q\n"
        + "q 1 0 0 1 72 300 cm /Loop Do Q\n" + text
    let page = pdf.reserve()
    pdf.set(page, "<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 612 792] "
        + "/Resources << /Font << /F1 \(font) 0 R >> "
        + "/XObject << /Huge \(huge) 0 R /Masked \(masked) 0 R /Loop \(loop) 0 R >> >> "
        + "/Contents \(contentStream(pdf, Array(content.utf8))) 0 R >>")
    pdf.set(pages, "<< /Type /Pages /Kids [\(page) 0 R] /Count 1 >>")
    pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R >>")
    pdf.write(root: catalog, to: outDir.appendingPathComponent("pdfhostile.pdf"))
}

// MARK: - Entry point

@main
enum PDFImageFixtures {
    static func main() {
        makeWordImagesPDF()
        makeTextLayerGuardsPDF()
        makeImagesPDF()
        makeOCRTablesPDF()
        makeOCRLayoutPDF(name: "ocrlayout.pdf", doubleSpaced: false)
        makeOCRLayoutPDF(name: "ocrlayout-double.pdf", doubleSpaced: true)
        makeOCROutlinePDF()
        makeOCRSidewaysPDF()
        makeHostilePDF()
    }
}
