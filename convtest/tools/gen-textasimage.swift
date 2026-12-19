// Generates the end-to-end fixtures for v2.2's handling of PDFs whose
// words are drawn as images:
//
//   textasimage.pdf — a 5-page "consultation paper" shaped like the
//     failing real document: every word is a picture, and the only real
//     text is list bullets and "Page N of 5" footers. That text layer is
//     at least 10 characters on every page, so 2.1.1 kept it and lost
//     every word. The whole v2.2 pipeline has to work for it to convert:
//     the trigger (PDFPageRoute), the render (PDFPageRenderer), tables
//     (PDFOCR), and the layout pass (OCRLayout).
//       p1  /ImageMask words, one stencil per word; numbered headings, a
//           justified paragraph, a bullet list with a nested level
//       p2  Word's restricted-font pattern (a 2x2 /Indexed base whose
//           /SMask is the word); a 3-level options list. Its text layer
//           is ONLY bullets: even the page number is a picture
//       p3  inline images (BI /IM true … ID … EI); hanging-indent
//           numbered questions
//       p4  Word's pattern plus a /Figure-tagged picture (the source of
//           PDFKit's U+FFFC) with a caption
//       p5  Word's pattern; a ruled table (navy header with white words)
//           with its "Table 1:" caption below
//     Every page: a picture-drawn running footer and a light diagonal
//     "SPECIMEN" watermark under the text.
//
//   textlayer-edge.pdf — pages with REAL text that must keep their text
//     layer, byte-exact, because nothing about them looks like words
//     drawn as images (the trigger's hard negatives):
//       p1  three words ("Thank you all")
//       p2  a grid of numbers: no "meaningful" words at all
//       p3  a title and a large photo
//       p4  a title and 16 small RGBA icons
//       p5  two paragraphs around a /Figure-tagged picture (U+FFFC must
//           be stripped, nothing else changed)
//
//   darkcover.pdf — a white-on-navy cover whose title is only 4 word
//     pictures over a real-text web address (see makeDarkCoverPDF)
//
//   ocrlineends.pdf — one paragraph whose every line ends in a
//     punctuation mark the page prints (see lineEndsParagraph)
//
//   ocrpagebreak.pdf — paragraphs that run on across two page breaks,
//     and a label in the margin at mid-page (see pageBreakText)
//
//   ocrrepairs.pdf — line ends, a watermark and figure captions that
//     the layout pass once got wrong (see makeRepairsPDF)
//
// All content is invented and neutral. Every file is written as raw PDF
// with PDFFixtureKit.swift, so regenerating them gives identical bytes.
// (textlayer-edge could be drawn with Quartz, but Quartz stamps every
// file with a creation date and a random document ID.)
//
// Build and run (regen-fixtures.sh does this):
//   swiftc -O -o gen PDFFixtureKit.swift gen-textasimage.swift
//   ./gen <output-dir>

import Foundation
import CoreText
import CoreGraphics

// MARK: - Page geometry

/// US Letter, in points.
let pageWidth: CGFloat = 612
let pageHeight: CGFloat = 792
/// Text column: 72 pt margins, 468 pt wide.
let leftMargin: CGFloat = 72
let columnWidth: CGFloat = 468
/// Distance between the tops of two lines of 11 pt body text. 15 pt is
/// 1.36x the type size, normal single spacing.
let bodyPitch: CGFloat = 15

// MARK: - Words as pictures

/// The three ways producers paint a word as a picture.
enum WordEncoding {
    /// An /ImageMask XObject: a 1-bit stencil filled with the current colour.
    case imageMask
    /// Word's restricted-font pattern: a 2x2 /Indexed base XObject whose
    /// /SMask carries the word (see wordPatternImage).
    case wordPattern
    /// An inline image (BI /IM true … EI) written into the content stream.
    case inline
}

/// Word pictures shared by the whole document: a word in a given style
/// and encoding is rasterised and written once, however often it appears
/// (that alone roughly halves the fixture's size).
final class WordImageLibrary {
    let pdf: PDFWriter
    private var bitmaps: [String: WordBitmap] = [:]
    private var images: [String: Int] = [:]

    init(pdf: PDFWriter) { self.pdf = pdf }

    func bitmap(_ word: String, size: CGFloat, bold: Bool, face: String? = nil) -> WordBitmap {
        let key = "\(word)|\(size)|\(bold)" + (face.map { "|" + $0 } ?? "")
        if let cached = bitmaps[key] { return cached }
        let bitmap = rasterise(word, size: size, bold: bold, face: face)
        bitmaps[key] = bitmap
        return bitmap
    }

    /// The XObject for a word. `colour` (6 hex digits) only matters for
    /// Word's pattern, whose colour lives in the base image's palette.
    func image(_ word: String, size: CGFloat, bold: Bool, encoding: WordEncoding, colour: String,
               face: String? = nil) -> Int {
        let key = "\(word)|\(size)|\(bold)|\(encoding)|\(colour)" + (face.map { "|" + $0 } ?? "")
        if let cached = images[key] { return cached }
        let bitmap = bitmap(word, size: size, bold: bold, face: face)
        let object: Int
        switch encoding {
        case .imageMask, .inline:
            object = pdf.add("<< /Type /XObject /Subtype /Image /Width \(bitmap.width) /Height \(bitmap.height) "
                + "/ImageMask true /BitsPerComponent 1 /Filter /FlateDecode >>", stream: flate(stencilBits(bitmap)))
        case .wordPattern:
            object = wordPatternImage(pdf, bitmap, colour: colour, maskBitsPerComponent: 1)
        }
        images[key] = object
        return object
    }
}

/// Ink colours: a near-black for body text (what Word uses) and white
/// for the table header.
enum Ink {
    case body, white

    /// PDF fill operator, for stencils.
    var fillOperator: String { self == .body ? "0.1 g" : "1 g" }
    /// Palette entry, for Word's pattern.
    var hex: String { self == .body ? "1A1A1A" : "FFFFFF" }
}

/// One page under construction, in drawing order. Positions use "top":
/// the distance from the page's top edge down to the top of a line's
/// word pictures, so the layout reads like the page.
struct ImageTextPage {
    let library: WordImageLibrary
    let encoding: WordEncoding
    private(set) var content: [UInt8] = []
    private(set) var xObjects: [String] = []
    private var namedObjects: Set<Int> = []

    init(library: WordImageLibrary, encoding: WordEncoding) {
        self.library = library
        self.encoding = encoding
    }

    mutating func emit(_ text: String) { content += Array(text.utf8) }

    /// Paints `text` as ONE picture (a "run": Word draws each stretch of
    /// same-formatted text as one image), with its left edge at `x`.
    mutating func run(_ text: String, x: CGFloat, top: CGFloat, size: CGFloat = 11, bold: Bool = false,
                      ink: Ink = .body, face: String? = nil) {
        let bitmap = library.bitmap(text, size: size, bold: bold, face: face)
        let y = pageHeight - top - bitmap.points.height
        let place = "\(bitmap.points.width) 0 0 \(bitmap.points.height) \(x) \(y) cm"
        switch encoding {
        case .imageMask:
            let name = xObjectName(library.image(text, size: size, bold: bold, encoding: .imageMask, colour: ink.hex,
                                                 face: face))
            emit("q \(ink.fillOperator) \(place) /\(name) Do Q\n")
        case .wordPattern:
            let name = xObjectName(library.image(text, size: size, bold: bold, encoding: .wordPattern, colour: ink.hex,
                                                 face: face))
            emit("q \(place) /\(name) Do Q\n")
        case .inline:
            emit("q \(ink.fillOperator) \(place) BI /W \(bitmap.width) /H \(bitmap.height) /IM true /BPC 1 ID\n")
            content += stencilBits(bitmap)
            emit("\nEI Q\n")
        }
    }

    /// Paints `text` wrapped to `width` and justified, one picture per
    /// word, the way Word draws justified text: every line but the last
    /// fills the width exactly. Returns the top of the line after the
    /// paragraph.
    /// With `runsOn`, the paragraph goes on on the next page, so its last
    /// line is justified too. With `ragged`, no line is justified (words
    /// keep their natural spacing, so lines stop short of the margin).
    mutating func paragraph(_ text: String, x: CGFloat, top: CGFloat, width: CGFloat = columnWidth,
                            size: CGFloat = 11, runsOn: Bool = false, ragged: Bool = false) -> CGFloat {
        paragraph(lines: wrap(text, width: width, size: size), x: x, top: top, width: width, size: size,
                  runsOn: runsOn, ragged: ragged)
    }

    /// The same with the line breaks given: `lines` are the paragraph's
    /// lines, each a list of words. For fixtures that need a particular
    /// word or mark at the end of a line.
    mutating func paragraph(lines: [[String]], x: CGFloat, top: CGFloat, width: CGFloat = columnWidth,
                            size: CGFloat = 11, runsOn: Bool = false, ragged: Bool = false,
                            face: String? = nil, pitch: CGFloat = bodyPitch) -> CGFloat {
        for (index, line) in lines.enumerated() {
            let widths = line.map { library.bitmap($0, size: size, bold: false, face: face).points.width }
            var gap = Self.wordSpace(size)
            if widths.reduce(0, +) + gap * CGFloat(line.count - 1) > width {
                fatalError("line too long for the column: \(line.joined(separator: " "))")
            }
            if !ragged, index < lines.count - 1 || runsOn, line.count > 1 {
                gap += (width - widths.reduce(0, +) - gap * CGFloat(line.count - 1)) / CGFloat(line.count - 1)
            }
            var wordX = x
            for (word, wordWidth) in zip(line, widths) {
                run(word, x: wordX, top: top + CGFloat(index) * pitch, size: size, face: face)
                wordX += wordWidth + gap
            }
        }
        return top + CGFloat(lines.count) * pitch
    }

    /// Greedy line breaking with the word pictures' own widths.
    private func wrap(_ text: String, width: CGFloat, size: CGFloat) -> [[String]] {
        var lines: [[String]] = [[]]
        var lineWidth: CGFloat = 0
        for word in text.split(separator: " ").map(String.init) {
            let wordWidth = library.bitmap(word, size: size, bold: false).points.width
            let needed = lines[lines.count - 1].isEmpty ? wordWidth : lineWidth + Self.wordSpace(size) + wordWidth
            if needed > width, !lines[lines.count - 1].isEmpty {
                lines.append([word])
                lineWidth = wordWidth
            } else {
                lines[lines.count - 1].append(word)
                lineWidth = needed
            }
        }
        return lines
    }

    /// REAL text (part of the text layer) on the baseline of a line of
    /// word pictures whose top is `top`, so a bullet sits beside its item
    /// exactly as Word draws it. Helvetica via WinAnsi: "\225" is "•".
    mutating func realText(_ text: String, x: CGFloat, top: CGFloat, size: CGFloat = 11) {
        emit("BT /F1 \(size) Tf \(x) \(Self.baseline(top: top, size: size)) Td (\(text)) Tj ET\n")
    }

    /// One big stencil, light grey, turned 45° about the page centre.
    /// Drawn first, so the text crosses over it.
    mutating func watermark(_ text: String, grey: String = "0.88") {
        let size: CGFloat = 80
        let bitmap = library.bitmap(text, size: size, bold: true)
        let name = xObjectName(library.image(text, size: size, bold: true, encoding: .imageMask, colour: Ink.body.hex))
        let (w, h) = (bitmap.points.width, bitmap.points.height)
        emit("q \(grey) g 0.7071 0.7071 -0.7071 0.7071 306 420 cm \(w) 0 0 \(h) \(-w / 2) \(-h / 2) cm /\(name) Do Q\n")
    }

    /// One bold stencil turned 90° (reading upwards) about (`centreX`,
    /// `centreTop`), the way a section title runs up a page's margin.
    mutating func sideways(_ text: String, centreX: CGFloat, centreTop: CGFloat, size: CGFloat) {
        let bitmap = library.bitmap(text, size: size, bold: true)
        let name = xObjectName(library.image(text, size: size, bold: true, encoding: .imageMask, colour: Ink.body.hex))
        let (w, h) = (bitmap.points.width, bitmap.points.height)
        emit("q 0.1 g 0 1 -1 0 \(centreX) \(pageHeight - centreTop) cm \(w) 0 0 \(h) \(-w / 2) \(-h / 2) cm /\(name) Do Q\n")
    }

    /// Resource name for an XObject, listed once per page.
    private mutating func xObjectName(_ object: Int) -> String {
        let name = "Im\(object)"
        if namedObjects.insert(object).inserted { xObjects.append("/\(name) \(object) 0 R") }
        return name
    }

    /// The gap between two word pictures. Each picture already has 1 pt
    /// of padding on both sides, so the visible gap is this plus 2 pt.
    static func wordSpace(_ size: CGFloat) -> CGFloat { size * 0.28 }

    /// The baseline of text whose word pictures' top is `top` (matching
    /// rasterise, which draws the text descent + 1 pt above the picture's
    /// bottom edge).
    static func baseline(top: CGFloat, size: CGFloat) -> CGFloat {
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let ascent = CTFontGetAscent(font), descent = CTFontGetDescent(font)
        let pictureHeight = ceil(ascent + descent) + 2
        return pageHeight - top - pictureHeight + descent + 1
    }
}

// MARK: - textasimage.pdf

/// The real-text bullet glyphs, as WinAnsi string literals.
let bullet = "\\225"           // •  first level
let subBullet = "o"            // o  second level (Word's Courier "o")
let optionDash = "-"           // -  the options list's outer level

/// Lists, as (marker, text) items; the marker's x sets the level.
struct ListItem {
    let marker: String
    let level: Int
    let text: String
    var bold = false
}

/// x of a list marker at each level, and of the text after it. 30 pt per
/// level, like Word's default list indents.
func markerX(level: Int) -> CGFloat { leftMargin + CGFloat(level) * 30 }
func itemTextX(level: Int) -> CGFloat { markerX(level: level) + 15 }

extension ImageTextPage {
    /// A list, one line per item (the items are short enough), 20 pt
    /// apart. Returns the top of the line after the list.
    mutating func list(_ items: [ListItem], top: CGFloat) -> CGFloat {
        for (index, item) in items.enumerated() {
            let lineTop = top + CGFloat(index) * 20
            realText(item.marker, x: markerX(level: item.level), top: lineTop)
            run(item.text, x: itemTextX(level: item.level), top: lineTop, bold: item.bold)
        }
        return top + CGFloat(items.count) * 20
    }

    /// The furniture on every page: a running footer drawn as pictures,
    /// and "Page N of 5" either as real text (most pages) or as pictures.
    mutating func footer(page: Int, of pages: Int, pageNumberAsPicture: Bool) {
        run("Cycle hire consultation draft", x: leftMargin, top: 748, size: 9)
        let pageNumber = "Page \(page) of \(pages)"
        if pageNumberAsPicture {
            run(pageNumber, x: 490, top: 748, size: 9)
        } else {
            realText(pageNumber, x: 490, top: 748, size: 9)
        }
    }
}

/// Page 5's table, header first.
let stationClassRows = [
    ["Station class", "Docks", "Typical location"],
    ["Class A", "10", "Residential street"],
    ["Class B", "12", "Market square"],
    ["Class C", "16", "Railway forecourt"],
    ["Class D", "20", "Seafront promenade"],
]

func makeTextAsImagePDF() {
    let pdf = PDFWriter()
    let catalog = pdf.reserve(), pages = pdf.reserve()
    let font = helveticaFont(pdf)
    let library = WordImageLibrary(pdf: pdf)
    let pageCount = 5
    var pageObjects: [Int] = []
    var structRoot: Int?

    func addPage(_ page: ImageTextPage, extraXObjects: [String] = [], figure: Bool = false) {
        let object = pdf.reserve()
        let contents = contentStream(pdf, page.content)
        pdf.set(object, "<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 \(Int(pageWidth)) \(Int(pageHeight))] "
            + "/Resources << /Font << /F1 \(font) 0 R >> /XObject << \((page.xObjects + extraXObjects).joined(separator: " ")) >> >> "
            + "/Contents \(contents) 0 R\(figure ? " /StructParents 0" : "") >>")
        if figure { structRoot = figureStructure(pdf, page: object) }
        pageObjects.append(object)
    }

    // p1: /ImageMask words. Introduction and aims.
    var p1 = ImageTextPage(library: library, encoding: .imageMask)
    p1.watermark("SPECIMEN")
    p1.run("1. Introduction", x: leftMargin, top: 72, size: 13, bold: true)
    var top = p1.paragraph("This paper sets out the proposed rules for a public cycle hire scheme in the harbour district. It explains how docking stations will be placed, how members will pay for each journey, and how the council will review the scheme after its first year of operation.", x: leftMargin, top: 100)
    p1.run("2. Aims of the scheme", x: leftMargin, top: top + 22, size: 13, bold: true)
    top = p1.list([
        ListItem(marker: bullet, level: 0, text: "Reduce short car trips between the railway station and the seafront."),
        ListItem(marker: bullet, level: 0, text: "Give residents a low-cost way to reach the weekly market."),
        ListItem(marker: subBullet, level: 1, text: "Concession fares for students and older residents."),
        ListItem(marker: subBullet, level: 1, text: "A free first half hour for every registered member."),
        ListItem(marker: bullet, level: 0, text: "Support local repair shops through a maintenance contract."),
    ], top: top + 50)
    _ = p1.paragraph("The council will publish a summary of all responses within three months of the closing date.", x: leftMargin, top: top + 16)
    p1.footer(page: 1, of: pageCount, pageNumberAsPicture: false)
    addPage(p1)

    // p2: Word's pattern. Its text layer is only the list markers (the
    // page number is a picture too): 2.1.1 output nothing but bullets.
    var p2 = ImageTextPage(library: library, encoding: .wordPattern)
    p2.watermark("SPECIMEN")
    p2.run("3. Proposed options", x: leftMargin, top: 72, size: 13, bold: true)
    top = p2.list([
        ListItem(marker: optionDash, level: 0, text: "Option 1:", bold: true),
        ListItem(marker: bullet, level: 1, text: "Stations are run by the council and funded from parking income."),
        ListItem(marker: bullet, level: 1, text: "Members pay a yearly fee and a small charge for each ride."),
        ListItem(marker: optionDash, level: 0, text: "Option 2:", bold: true),
        ListItem(marker: bullet, level: 1, text: "A private operator runs the stations under a ten year licence."),
        ListItem(marker: subBullet, level: 2, text: "The operator keeps all ride income."),
        ListItem(marker: subBullet, level: 2, text: "The council approves every new station."),
    ], top: 100)
    _ = p2.paragraph("Both options keep the same fares for the first two years. Comments on either option are welcome until the end of the consultation period.", x: leftMargin, top: top + 16)
    p2.footer(page: 2, of: pageCount, pageNumberAsPicture: true)
    addPage(p2)

    // p3: inline images. Numbered questions with hanging indents.
    var p3 = ImageTextPage(library: library, encoding: .inline)
    p3.watermark("SPECIMEN")
    p3.run("4. Questions for consultees", x: leftMargin, top: 72, size: 13, bold: true)
    p3.run("Please answer the questions below in your response.", x: leftMargin, top: 100)
    top = 130
    for (number, question) in [
        "Do you agree that the scheme should start with twenty docking stations near the harbour and the old town?",
        "Should members be able to return a cycle to any station, including the stations outside the district?",
        "What fare would you consider fair for a single ride of up to thirty minutes?",
    ].enumerated() {
        p3.run("\(number + 1)-", x: leftMargin, top: top)
        top = p3.paragraph(question, x: leftMargin + 20, top: top, width: columnWidth - 20) + 14
    }
    p3.run("Responses can be sent:", x: leftMargin, top: top + 8)
    _ = p3.list([
        ListItem(marker: bullet, level: 0, text: "by email to the scheme office"),
        ListItem(marker: bullet, level: 0, text: "by post to the town hall"),
    ], top: top + 30)
    p3.footer(page: 3, of: pageCount, pageNumberAsPicture: false)
    addPage(p3)

    // p4: Word's pattern and a /Figure-tagged picture with its caption.
    var p4 = ImageTextPage(library: library, encoding: .wordPattern)
    p4.watermark("SPECIMEN")
    p4.run("5. Station design", x: leftMargin, top: 72, size: 13, bold: true)
    _ = p4.paragraph("Each docking station holds between eight and sixteen cycles and has a payment terminal at one end.", x: leftMargin, top: 100)
    let picture = gradientImage(pdf, width: 60, height: 40)
    p4.emit("/Figure << /MCID 0 >> BDC q 240 0 0 160 186 \(pageHeight - 310) cm /Pic Do Q EMC\n")
    p4.run("Figure 1: Layout of a typical docking station", x: 186, top: 318, size: 10)
    _ = p4.list([
        ListItem(marker: bullet, level: 0, text: "Stations sit on paved ground with step-free access."),
        ListItem(marker: bullet, level: 0, text: "Each terminal accepts bank cards and the scheme app."),
        ListItem(marker: bullet, level: 0, text: "Lighting stays on from dusk until midnight."),
    ], top: 360)
    p4.footer(page: 4, of: pageCount, pageNumberAsPicture: false)
    addPage(p4, extraXObjects: ["/Pic \(picture) 0 R"], figure: true)

    // p5: Word's pattern. A ruled table, caption below.
    var p5 = ImageTextPage(library: library, encoding: .wordPattern)
    p5.watermark("SPECIMEN")
    p5.run("6. Station classes", x: leftMargin, top: 72, size: 13, bold: true)
    p5.run("The scheme will use four classes of station, as listed below.", x: leftMargin, top: 100)
    // Same geometry as ocrtables.pdf's table, which Vision reads exactly.
    let columns: [CGFloat] = [72, 200, 330, 540]
    let rowHeight: CGFloat = 24, tableTop: CGFloat = 130
    let tableBottom = tableTop + rowHeight * CGFloat(stationClassRows.count)
    // The navy header fill and the rules sit inside q … Q, so their
    // colours don't leak into the real text drawn after the table.
    p5.emit("q 0.05 0.1 0.35 rg \(columns[0]) \(pageHeight - tableTop - rowHeight) \(columns[3] - columns[0]) \(rowHeight) re f Q\n")
    for (rowIndex, row) in stationClassRows.enumerated() {
        for (column, cell) in row.enumerated() {
            p5.run(cell, x: columns[column] + 8, top: tableTop + CGFloat(rowIndex) * rowHeight + 5,
                   bold: rowIndex == 0, ink: rowIndex == 0 ? .white : .body)
        }
    }
    p5.emit("q 0 G 0.75 w\n")
    for rule in 0...stationClassRows.count {
        let y = pageHeight - tableTop - CGFloat(rule) * rowHeight
        p5.emit("\(columns[0]) \(y) m \(columns[3]) \(y) l S\n")
    }
    for x in columns { p5.emit("\(x) \(pageHeight - tableTop) m \(x) \(pageHeight - tableBottom) l S\n") }
    p5.emit("Q\n")
    p5.run("Table 1: Station classes and dock counts", x: 200, top: tableBottom + 8, size: 10)
    _ = p5.list([
        ListItem(marker: bullet, level: 0, text: "Class D stations open in the second year."),
        ListItem(marker: bullet, level: 0, text: "Dock counts may change after the review."),
    ], top: tableBottom + 50)
    p5.footer(page: 5, of: pageCount, pageNumberAsPicture: false)
    addPage(p5)

    pdf.set(pages, "<< /Type /Pages /Kids [\(references(pageObjects))] /Count \(pageObjects.count) >>")
    pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R /MarkInfo << /Marked true >> /StructTreeRoot \(structRoot!) 0 R >>")
    pdf.write(root: catalog, to: outputDirectory.appendingPathComponent("textasimage.pdf"))
}

// MARK: - textlayer-edge.pdf

/// p2's grid: 10 rows of 5 numbers, none of them a word.
func numberGridRows() -> [[String]] {
    (0..<10).map { row in
        (0..<5).map { column in String(format: "%d.%02d", (row * 7 + column * 13) % 97, (row * 31 + column) % 100) }
    }
}

/// An RGB "landscape photo": a sky that darkens towards the top and a
/// green hill with a curved ridge. Big enough to be a picture, and its
/// flat colour runs compress to a few KB.
func photoImage(_ pdf: PDFWriter, width: Int, height: Int) -> Int {
    var pixels = [UInt8](repeating: 0, count: width * height * 3)
    for y in 0..<height {                       // row 0 is the top
        for x in 0..<width {
            let ridge = height / 2 + Int(10 * sin(Double(x) / Double(width) * 2 * .pi))
            let colour: [UInt8] = y < ridge
                ? [UInt8(90 + y * 2 / 3), UInt8(150 + y / 2), 230]   // sky
                : [60, UInt8(150 - (y - ridge) / 2), 70]              // hill
            pixels.replaceSubrange((y * width + x) * 3 ..< (y * width + x) * 3 + 3, with: colour)
        }
    }
    return pdf.add("<< /Type /XObject /Subtype /Image /Width \(width) /Height \(height) "
        + "/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode >>", stream: flate(pixels))
}

/// A 32x32 RGBA icon: a solid colour with a disc-shaped /SMask of the
/// same size. Same-size masks are how RGBA pictures are stored, and the
/// census must not count them as words (the base isn't tiny).
func iconImage(_ pdf: PDFWriter, index: Int, discMask: Int) -> Int {
    let colour = [UInt8(index % 3 * 120), 100, UInt8(index % 5 * 60)]
    let pixels = (0..<(32 * 32)).flatMap { _ in colour }
    return pdf.add("<< /Type /XObject /Subtype /Image /Width 32 /Height 32 /ColorSpace /DeviceRGB "
        + "/BitsPerComponent 8 /Filter /FlateDecode /SMask \(discMask) 0 R >>", stream: flate(pixels))
}

let figureNoteLines = [
    "Twelve volunteers planted two hundred bulbs along the river path.",
    "The children's group painted new signs for the herb beds.",
]
let figureNoteClosingLines = [
    "Next month we will repair the fence beside the pond.",
    "Please bring gloves, a trowel and a bottle of water.",
]

func makeTextLayerEdgePDF() {
    let pdf = PDFWriter()
    let catalog = pdf.reserve(), pages = pdf.reserve()
    let font = helveticaFont(pdf)
    var pageObjects: [Int] = []
    var structRoot: Int?

    func addPage(_ content: String, xObjects: String = "", figure: Bool = false) {
        let object = pdf.reserve()
        pdf.set(object, "<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 612 792] "
            + "/Resources << /Font << /F1 \(font) 0 R >> /XObject << \(xObjects) >> >> "
            + "/Contents \(contentStream(pdf, Array(content.utf8))) 0 R\(figure ? " /StructParents 0" : "") >>")
        if figure { structRoot = figureStructure(pdf, page: object) }
        pageObjects.append(object)
    }

    // p1: three words, 13 characters: just past the length check.
    addPage("BT /F1 28 Tf 220 400 Td (Thank you all) Tj ET\n")

    // p2: numbers only.
    var grid = ""
    for (row, values) in numberGridRows().enumerated() {
        for (column, value) in values.enumerated() {
            grid += "BT /F1 11 Tf \(72 + column * 90) \(720 - row * 24) Td (\(value)) Tj ET\n"
        }
    }
    addPage(grid)

    // p3: a title slide with a large photo.
    let photo = photoImage(pdf, width: 160, height: 120)
    addPage("BT /F1 28 Tf 60 720 Td (Field Trip Highlights 2026) Tj ET\n"
        + "q 492 0 0 369 60 160 cm /Photo Do Q\n", xObjects: "/Photo \(photo) 0 R")

    // p4: a title and 16 RGBA icons in a 4x4 grid, 40 pt each.
    let disc = pdf.add("<< /Type /XObject /Subtype /Image /Width 32 /Height 32 /ColorSpace /DeviceGray "
        + "/BitsPerComponent 8 /Filter /FlateDecode >>", stream: flate((0..<(32 * 32)).map { i in
            let dx = i % 32 - 16, dy = i / 32 - 16
            return dx * dx + dy * dy <= 196 ? 255 : 0
        }))
    var iconContent = "BT /F1 24 Tf 60 720 Td (Our toolbox at a glance) Tj ET\n"
    var iconResources: [String] = []
    for index in 0..<16 {
        iconResources.append("/Icon\(index) \(iconImage(pdf, index: index, discMask: disc)) 0 R")
        iconContent += "q 40 0 0 40 \(60 + index % 4 * 120) \(560 - index / 4 * 110) cm /Icon\(index) Do Q\n"
    }
    addPage(iconContent, xObjects: iconResources.joined(separator: " "))

    // p5: a /Figure-tagged picture between two paragraphs.
    let picture = gradientImage(pdf, width: 60, height: 40)
    addPage(textLines(figureNoteLines, top: 700)
        + "/Figure << /MCID 0 >> BDC q 180 0 0 120 72 530 cm /Pic Do Q EMC\n"
        + textLines(figureNoteClosingLines, top: 500), xObjects: "/Pic \(picture) 0 R", figure: true)

    pdf.set(pages, "<< /Type /Pages /Kids [\(references(pageObjects))] /Count \(pageObjects.count) >>")
    pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R /MarkInfo << /Marked true >> /StructTreeRoot \(structRoot!) 0 R >>")
    pdf.write(root: catalog, to: outputDirectory.appendingPathComponent("textlayer-edge.pdf"))
}

// MARK: - darkcover.pdf

/// A one-page cover printed white on navy, shaped like the covers of the
/// real words-as-images documents: a full-page navy fill; the title as
/// two line-long pictures and the date as two one-word pictures (4
/// stencils, fewer than PDFPageRoute.minimumGlyphRunImages, but 2 of
/// them line-shaped); and a web address in real text, the page's whole
/// text layer. 2.2.0 kept that layer and lost the title. The page is
/// dark, so it is also read in negative (OCRDarkPage), and the title
/// must come out once: the two readings merged, not doubled.
func makeDarkCoverPDF() {
    let pdf = PDFWriter()
    let catalog = pdf.reserve(), pages = pdf.reserve()
    let font = helveticaFont(pdf)
    let library = WordImageLibrary(pdf: pdf)
    var cover = ImageTextPage(library: library, encoding: .imageMask)

    /// Paints `text` as one white picture, centred on the page.
    func centredRun(_ text: String, top: CGFloat, size: CGFloat, bold: Bool) {
        let width = library.bitmap(text, size: size, bold: bold).points.width
        cover.run(text, x: ((pageWidth - width) / 2).rounded(), top: top, size: size, bold: bold, ink: .white)
    }
    cover.emit("q 0.02 0.04 0.3 rg 0 0 \(pageWidth) \(pageHeight) re f Q\n")
    centredRun("Cycle hire scheme for the harbour district", top: 300, size: 20, bold: true)
    centredRun("Public consultation paper", top: 336, size: 20, bold: true)
    cover.run("March", x: 256, top: 420, size: 14, ink: .white)
    cover.run("2026", x: 303, top: 420, size: 14, ink: .white)
    cover.emit("q 1 g\n")
    cover.realText("www.example.org", x: 262, top: 740, size: 12)
    cover.emit("Q\n")

    let object = pdf.reserve()
    pdf.set(object, "<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 \(Int(pageWidth)) \(Int(pageHeight))] "
        + "/Resources << /Font << /F1 \(font) 0 R >> /XObject << \(cover.xObjects.joined(separator: " ")) >> >> "
        + "/Contents \(contentStream(pdf, cover.content)) 0 R >>")
    pdf.set(pages, "<< /Type /Pages /Kids [\(object) 0 R] /Count 1 >>")
    pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R >>")
    pdf.write(root: catalog, to: outputDirectory.appendingPathComponent("darkcover.pdf"))
}

// MARK: - ocrlineends.pdf

/// A page whose every line ends in punctuation the page really prints,
/// for OCRLineEnds, which reads the marks at the end of each OCR'd line
/// from the ink: it must leave right marks alone. Each of , ; : and .
/// ends one line before a lowercase line and one before a capital (the
/// period before lowercase is "e.g.", the one case where OCRLineEnds may
/// drop a period, when the page shows none). Every line fills 87-98% of
/// the column before justification: with wider gaps, Vision splits a
/// line in two.
let lineEndsParagraph = [
    "The harbour ferry leaves the north pier every twenty minutes from early morning,",
    "and the evening boats call at the boatyard, the lighthouse steps and Mill Lane,",
    "Castle Gate and the fish market before they return to the north pier at night;",
    "on public holidays the boats keep to the shorter winter route around Gull Point;",
    "Sunday crossings stop at the lighthouse steps only. Tickets come in three kinds:",
    "Single, Return and Season, and every ticket is valid on the harbour buses too.",
    "Two rules apply to all passengers on board the ferry during the summer season:",
    "bicycles travel free on the lower deck, and any large item of luggage or sports kit, e.g.",
    "a pram or a surfboard, must be left in the rack beside the wheelhouse door.",
]

func makeLineEndsPDF() {
    let pdf = PDFWriter()
    let catalog = pdf.reserve(), pages = pdf.reserve()
    var page = ImageTextPage(library: WordImageLibrary(pdf: pdf), encoding: .imageMask)
    page.run("Harbour ferry timetable", x: leftMargin, top: 72, size: 13, bold: true)
    _ = page.paragraph(lines: lineEndsParagraph.map { $0.split(separator: " ").map(String.init) },
                       x: leftMargin, top: 100)
    let object = pdf.reserve()
    pdf.set(object, "<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 \(Int(pageWidth)) \(Int(pageHeight))] "
        + "/Resources << /XObject << \(page.xObjects.joined(separator: " ")) >> >> "
        + "/Contents \(contentStream(pdf, page.content)) 0 R >>")
    pdf.set(pages, "<< /Type /Pages /Kids [\(object) 0 R] /Count 1 >>")
    pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R >>")
    pdf.write(root: catalog, to: outputDirectory.appendingPathComponent("ocrlineends.pdf"))
}

// MARK: - ocrpagebreak.pdf

/// Three pages whose paragraphs run on across the page breaks, for the
/// layout pass's page-break rule (OCRJoinLadder, Rule 0) and its
/// read-ahead labels:
///   p1 → p2  the last line on p1 ends in "e.g." (a period that doesn't
///            end the sentence); p2 goes on in lowercase
///   p2       a bold "Note:" in the left margin at mid-page, beside the
///            first line of a paragraph: it stays where it sits, never
///            inside the sentence carried over from p1
///   p2 → p3  the sentence ends in one lowercase line at the top of p3,
///            which stands clear of the paragraph below by a blank line
///            (as a running header would)
/// The paragraphs that run on are cut where the greedy wrap ends a line
/// (measured: their last lines fill 98% and 92% of the column).
let pageBreakText = [
    // p1
    "The reading room on the first floor is open from nine in the morning until six in the evening on weekdays, and from ten until four on Saturdays. It closes on Sundays and on public holidays, and for one week each summer while the floors are cleaned and the shelves are checked.",
    "Anyone who lives, works or studies in the county may join the library free of charge. New members fill in a short form at the front desk and show one document with their name and a proof of address. Most documents are accepted at the desk, and staff will say at once if something else is needed. Children under twelve join with a parent or a carer, who signs the form on their behalf. Members who move to a new address should tell the desk within a month, and members who lose their card can ask for a new one for a small fee. Visitors from outside the county can use the reading room without a card, but they need a card of their own to borrow books, and they are asked to bring a second document that shows both their full name and their current home address, e.g.",
    // p2
    "a utility bill or a reader card from another branch, before their first loan is made.",
    "Members may borrow up to twelve books at a time for three weeks. Loans can be renewed twice at the desk, by phone or online, unless another member has reserved the book. Late returns pay a small daily charge, which stops once the charge reaches the price of a new paperback.",
    "Reserved books wait on the shelf behind the desk for one week after the member is told that they are ready. Books that are not collected go back on the open shelves or to the next member in the queue.",
    "The study rooms on the second floor can be booked up to two weeks ahead. Each booking lasts two hours, and a member may hold two bookings in the same week. Rooms are booked at the front desk or through the library website, and the booking is shown on a screen beside each door. Rooms that are not claimed by the member who booked them are released by the desk staff to the next reader in the queue after",
    // p3
    "fifteen minutes, and the change is noted in the daily log.",
    "Group rooms hold up to eight people and have a large table, a whiteboard and a screen that any laptop can use. Food is not allowed in the study rooms, but water bottles with a lid are welcome everywhere in the building.",
]

func makePageBreakPDF() {
    let pdf = PDFWriter()
    let catalog = pdf.reserve(), pages = pdf.reserve()
    let library = WordImageLibrary(pdf: pdf)
    var pageObjects: [Int] = []

    func addPage(_ page: ImageTextPage) {
        let object = pdf.reserve()
        pdf.set(object, "<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 \(Int(pageWidth)) \(Int(pageHeight))] "
            + "/Resources << /XObject << \(page.xObjects.joined(separator: " ")) >> >> "
            + "/Contents \(contentStream(pdf, page.content)) 0 R >>")
        pageObjects.append(object)
    }

    // p1: two headed sections; the second's paragraph runs on.
    var p1 = ImageTextPage(library: library, encoding: .imageMask)
    p1.run("1. Opening hours", x: leftMargin, top: 72, size: 13, bold: true)
    var top = p1.paragraph(pageBreakText[0], x: leftMargin, top: 100)
    p1.run("2. Joining the library", x: leftMargin, top: top + 22, size: 13, bold: true)
    _ = p1.paragraph(pageBreakText[1], x: leftMargin, top: top + 50, runsOn: true)
    addPage(p1)

    // p2: the margin label sits beside the first line of the study rooms
    // paragraph, the page's last, which runs on to p3.
    var p2 = ImageTextPage(library: library, encoding: .imageMask)
    top = 72
    for text in pageBreakText[2...4] { top = p2.paragraph(text, x: leftMargin, top: top) + 10 }
    p2.run("3. Study rooms", x: leftMargin, top: top + 12, size: 13, bold: true)
    top += 40
    p2.run("Note:", x: 30, top: top, bold: true)
    _ = p2.paragraph(pageBreakText[5], x: leftMargin, top: top, runsOn: true)
    addPage(p2)

    // p3: one line, a blank line, then the paragraph after it. The top
    // margin is narrower here, so the line sits in the header band
    // (OCRDocumentContext.marginBandFraction), where a line that stands
    // clear of the body could be a running header.
    var p3 = ImageTextPage(library: library, encoding: .imageMask)
    top = p3.paragraph(pageBreakText[6], x: leftMargin, top: 48) + bodyPitch
    _ = p3.paragraph(pageBreakText[7], x: leftMargin, top: top)
    addPage(p3)

    pdf.set(pages, "<< /Type /Pages /Kids [\(references(pageObjects))] /Count \(pageObjects.count) >>")
    pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R >>")
    pdf.write(root: catalog, to: outputDirectory.appendingPathComponent("ocrpagebreak.pdf"))
}

// MARK: - ocrrepairs.pdf

/// p1's lines, set in 12 pt Courier and justified, so each ends at the
/// margin on a Roman numeral. Courier's serifed "I" is about as wide as
/// a period: at 8 pt an earlier line-end check took a final "II" for
/// stray marks and cut it. Type that small is now left as read (under
/// OCRLineEnds.minimumXHeight), so the lines are set large enough for
/// the check to read their ink (12 pt Courier: about 15 px of x-height).
let repairsNumeralLines = [
    "The new berth by the north pier opens to the boats in Phase II",
    "while the old landing stage by the fish market closes in Part III",
    "and the fares are printed on the boards at the quay in Annex III",
    "The town museum tells the story of the harbour under Henry VIII",
    "and the guides who lead the walks hold a licence of Grade II",
    "The timetable for the short winter route is printed in Class II",
    "Every crew checks the rules before each trip, as set in Book II",
    "the end of the notes.",
]

/// The words before each of p1's numerals, and the numeral's length.
let repairsNumeralEnds = [("Phase", 2), ("Part", 3), ("Annex", 3), ("Henry", 4), ("Grade", 2), ("Class", 2), ("Book", 2)]

/// p4's paragraph after the uncaptioned figure: ragged right, wrapped
/// so that its second line starts "Figure 3." mid-sentence, the way
/// prose that refers to a figure wraps.
let repairsFigureProse = "The average speed of the island boats in each month of the busy year is shown in Figure 3. "
    + "The boats slow down in the winter months, when the sea is rough, the days are short and the crews keep to "
    + "the inner channel."

/// p4's caption under the second figure: two lines, each centred under
/// the picture.
let repairsCaption = ["Figure 2: Ferry routes across the bay in the summer season,", "with the winter route as a dashed line"]

/// Four pages for repairs to the layout pass, each a case an earlier
/// build got wrong:
///   p1  12 pt Courier lines ending in Roman numerals at the margin
///       (OCRLineEnds must leave them alone)
///   p2  a diagonal "SPECIMEN" watermark, which p3 repeats: read on two
///       pages, it is a watermark, and its outline here is what p3's
///       lines are measured against
///   p3  a bold title running up the left margin across the watermark:
///       the watermark goes, the title stays (OCRDocumentContext's
///       watermark scraps)
///   p4  two /Figure-tagged pictures: the first has no caption, and the
///       ragged paragraph below it has a line starting "Figure 3.",
///       which stays in the paragraph; the second has a two-line
///       centred caption, which is one caption (OCRFigureLayout)
func makeRepairsPDF() {
    let pdf = PDFWriter()
    let catalog = pdf.reserve(), pages = pdf.reserve()
    let library = WordImageLibrary(pdf: pdf)
    var pageObjects: [Int] = []

    func addPage(_ page: ImageTextPage, extraXObjects: [String] = [], structParents: Int? = nil) -> Int {
        let object = pdf.reserve()
        pdf.set(object, "<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 \(Int(pageWidth)) \(Int(pageHeight))] "
            + "/Resources << /XObject << \((page.xObjects + extraXObjects).joined(separator: " ")) >> >> "
            + "/Contents \(contentStream(pdf, page.content)) 0 R"
            + (structParents.map { " /StructParents \($0)" } ?? "") + " >>")
        pageObjects.append(object)
        return object
    }

    // p1: the numerals.
    var p1 = ImageTextPage(library: library, encoding: .imageMask)
    p1.run("1. Harbour works", x: leftMargin, top: 72, size: 13, bold: true)
    _ = p1.paragraph(lines: repairsNumeralLines.map { $0.split(separator: " ").map(String.init) },
                     x: leftMargin, top: 100, size: 12, face: "Courier", pitch: 17)
    _ = addPage(p1)

    // p2: the watermark, and a paragraph clear of it above.
    var p2 = ImageTextPage(library: library, encoding: .imageMask)
    p2.watermark("SPECIMEN", grey: "0.7")
    p2.run("2. Tides", x: leftMargin, top: 72, size: 13, bold: true)
    _ = p2.paragraph("High water at the north pier comes about forty minutes after high water at the harbour mouth, "
        + "and the charts in the ferry office show both. Spring tides rise a little higher and fall a little lower "
        + "than the others, so the timetable for those weeks moves the first and the last crossings by a quarter of "
        + "an hour, and the crews post the new times on the board beside the gangway.", x: leftMargin, top: 100)
    _ = addPage(p2)

    // p3: the sideways title, at the watermark's left, about two of its
    // letter heights from the watermark's centre line. One paragraph
    // ends above the watermark and one starts below it: a line that
    // crosses it reads poorly.
    var p3 = ImageTextPage(library: library, encoding: .imageMask)
    p3.watermark("SPECIMEN", grey: "0.7")
    p3.run("3. Sea charts", x: leftMargin, top: 72, size: 13, bold: true)
    p3.sideways("BERTHS", centreX: 150, centreTop: 340, size: 60)
    _ = p3.paragraph("Low water uncovers the sand bar off Gull Point, so the boats keep to the marked channel beside the outer wall until the tide turns.", x: 210, top: 200, width: 330)
    _ = p3.paragraph("The charts in the ferry office are brought up to date in the spring of each year, once the channel and the sand bar have been surveyed.", x: 210, top: 580, width: 330)
    _ = addPage(p3)

    // p4: the figures.
    var p4 = ImageTextPage(library: library, encoding: .imageMask)
    p4.run("4. Routes", x: leftMargin, top: 72, size: 13, bold: true)
    var top = p4.paragraph("The island boats follow two routes, one for the summer and one for the winter, and the crews choose between them each morning.", x: leftMargin, top: 100) + 10
    let picture = gradientImage(pdf, width: 60, height: 40)
    p4.emit("/Figure << /MCID 0 >> BDC q 240 0 0 120 186 \(pageHeight - top - 120) cm /Pic Do Q EMC\n")
    top += 120 + 16
    // The same greedy wrapping as paragraph(_:): the second line must
    // start with "Figure".
    var lineWidth: CGFloat = -ImageTextPage.wordSpace(11)
    let secondLineStart = repairsFigureProse.split(separator: " ").first {
        lineWidth += ImageTextPage.wordSpace(11) + library.bitmap(String($0), size: 11, bold: false).points.width
        return lineWidth > columnWidth
    }
    guard secondLineStart == "Figure" else { fatalError("ocrrepairs: the prose's second line doesn't start with 'Figure'") }
    top = p4.paragraph(repairsFigureProse, x: leftMargin, top: top, ragged: true) + 14
    p4.emit("/Figure << /MCID 1 >> BDC q 240 0 0 120 186 \(pageHeight - top - 120) cm /Pic Do Q EMC\n")
    top += 120 + 8
    for line in repairsCaption {
        let width = library.bitmap(line, size: 10, bold: false).points.width
        p4.run(line, x: 306 - width / 2, top: top, size: 10)
        top += 13
    }
    _ = p4.paragraph("Both routes call at the lighthouse steps, and the winter route adds a stop at the boatyard on market days.", x: leftMargin, top: top + 16)
    let p4Object = addPage(p4, extraXObjects: ["/Pic \(picture) 0 R"], structParents: 0)

    // The structure tree: p4's two pictures, MCIDs 0 and 1.
    let structRoot = pdf.reserve()
    let figures = (0..<2).map {
        pdf.add("<< /Type /StructElem /S /Figure /P \(structRoot) 0 R /Pg \(p4Object) 0 R /K \($0) /Alt (A picture) >>")
    }
    let parentTree = pdf.add("<< /Nums [0 [\(references(figures))]] >>")
    pdf.set(structRoot, "<< /Type /StructTreeRoot /K [\(references(figures))] /ParentTree \(parentTree) 0 R /ParentTreeNextKey 1 >>")

    pdf.set(pages, "<< /Type /Pages /Kids [\(references(pageObjects))] /Count \(pageObjects.count) >>")
    pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R /MarkInfo << /Marked true >> /StructTreeRoot \(structRoot) 0 R >>")
    pdf.write(root: catalog, to: outputDirectory.appendingPathComponent("ocrrepairs.pdf"))
}

// MARK: - Entry point

let outputDirectory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

@main
enum TextAsImageFixtures {
    static func main() {
        makeTextAsImagePDF()
        makeTextLayerEdgePDF()
        makeDarkCoverPDF()
        makeLineEndsPDF()
        makePageBreakPDF()
        makeRepairsPDF()
    }
}
