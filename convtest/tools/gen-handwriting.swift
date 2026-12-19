// Generates handwriting.pdf: synthetic "vector ink" pages the way
// note-taking apps export handwriting, plus two control pages that must
// NOT count as ink. All words are invented for the fixture.
//
//   page 1  ink: a title, two dot bullets, hand-drawn ▷ sub-items
//   page 2  ink in three colours, a short formula
//   page 3  control: printed text converted to outlines (Helvetica, one
//           filled path per glyph, as design tools export it)
//   page 4  control: page 1's handwriting font, one path per contour
//           like the ink pages, but without the per-glyph jitter, so
//           every "e" is the same shape (PDFInkCensus's repetition test)
//
// Ink: a handwriting-style system font's glyph outlines (Noteworthy),
// each glyph slightly rotated, scaled and lifted by a seeded generator
// (no two strokes repeat, as with a pen), each contour its own filled
// path: outer contours in ink, holes in paper white. ▷ bullets are
// single round-capped pen strokes; dot bullets short round-capped strokes.
// No text layer, no images. Deterministic: no dates, no IDs.
//
//   swiftc -O -o gen PDFFixtureKit.swift gen-handwriting.swift && ./gen <samplesDir>

import Foundation
import CoreText
import CoreGraphics

/// Deterministic jitter (a 64-bit LCG), so regenerating gives identical bytes.
struct Jitter {
    var state: UInt64 = 0x9E3779B97F4A7C15
    mutating func next(_ range: ClosedRange<CGFloat>) -> CGFloat {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let unit = CGFloat(state >> 11) / CGFloat(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }
}

/// PDF path operators for one subpath. `dense` writes every segment as
/// two cubic curves, the way pen apps sample a stroke's outline
/// (measured on real notebooks: 20-50 curve segments per stroke; a
/// font's contours have about 16, lines included); otherwise lines stay
/// lines and quadratics become one cubic each. Coordinates are written
/// to 0.1 pt, which keeps the file small (PDFInkCensus compares shapes
/// to 0.1 pt too).
func operators(_ elements: [(CGPathElementType, [CGPoint])], dense: Bool = false) -> String {
    var ops: [String] = []
    var current = CGPoint.zero
    func f(_ v: CGFloat) -> String { String(format: "%.1f", v) }
    func lerp(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) }
    /// Appends the cubic current-c1-c2-end, split in two if dense.
    func cubic(_ c1: CGPoint, _ c2: CGPoint, _ end: CGPoint) {
        guard dense else {
            ops.append("\(f(c1.x)) \(f(c1.y)) \(f(c2.x)) \(f(c2.y)) \(f(end.x)) \(f(end.y)) c"); current = end; return
        }
        // Split at t = 1/2 (de Casteljau): current-a-d-m, then m-e-c-end.
        let a = lerp(current, c1, 0.5), b = lerp(c1, c2, 0.5), c = lerp(c2, end, 0.5)
        let d = lerp(a, b, 0.5), e = lerp(b, c, 0.5), m = lerp(d, e, 0.5)
        ops.append("\(f(a.x)) \(f(a.y)) \(f(d.x)) \(f(d.y)) \(f(m.x)) \(f(m.y)) c")
        ops.append("\(f(e.x)) \(f(e.y)) \(f(c.x)) \(f(c.y)) \(f(end.x)) \(f(end.y)) c"); current = end
    }
    var start = CGPoint.zero
    for (type, p) in elements {
        switch type {
        case .moveToPoint: ops.append("\(f(p[0].x)) \(f(p[0].y)) m"); current = p[0]; start = p[0]
        case .addLineToPoint:
            if dense { cubic(lerp(current, p[0], 1 / 3), lerp(current, p[0], 2 / 3), p[0]) }
            else { ops.append("\(f(p[0].x)) \(f(p[0].y)) l"); current = p[0] }
        case .addQuadCurveToPoint:
            cubic(lerp(current, p[0], 2 / 3), lerp(p[1], p[0], 2 / 3), p[1])
        case .addCurveToPoint: cubic(p[0], p[1], p[2])
        case .closeSubpath:
            if dense && current != start { cubic(lerp(current, start, 1 / 3), lerp(current, start, 2 / 3), start) }
            ops.append("h"); current = start
        @unknown default: break
        }
    }
    return ops.joined(separator: " ")
}

/// A glyph path split into its contours, each with its bounding box.
func contours(_ path: CGPath) -> [(elements: [(CGPathElementType, [CGPoint])], box: CGRect)] {
    var result: [[(CGPathElementType, [CGPoint])]] = []
    path.applyWithBlock { element in
        let type = element.pointee.type
        let count: Int
        switch type {
        case .moveToPoint, .addLineToPoint: count = 1
        case .addQuadCurveToPoint: count = 2
        case .addCurveToPoint: count = 3
        default: count = 0
        }
        let points = (0..<count).map { element.pointee.points[$0] }
        if type == .moveToPoint || result.isEmpty { result.append([]) }
        result[result.count - 1].append((type, points))
    }
    return result.map { elements in
        let points = elements.flatMap(\.1)
        let xs = points.map(\.x), ys = points.map(\.y)
        return (elements, CGRect(x: xs.min() ?? 0, y: ys.min() ?? 0,
                                 width: (xs.max() ?? 0) - (xs.min() ?? 0), height: (ys.max() ?? 0) - (ys.min() ?? 0)))
    }
}

enum Style { case ink(jitter: Bool), printed }

/// `text` at (x, y) as glyph outlines.
/// ink: one path per contour, round caps and joins; a contour inside
/// another contour's box is a hole and is painted paper white after it.
/// printed: one filled path per glyph (all contours), default caps.
func outlined(_ text: String, font: CTFont, x: CGFloat, y: CGFloat, colour: String, style: Style,
              jitter: inout Jitter) -> String {
    let line = CTLineCreateWithAttributedString(
        NSAttributedString(string: text, attributes: [kCTFontAttributeName as NSAttributedString.Key: font]))
    var out = ""
    for run in CTLineGetGlyphRuns(line) as! [CTRun] {
        let count = CTRunGetGlyphCount(run)
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
        CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
        let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
        for (glyph, position) in zip(glyphs, positions) {
            var transform = CGAffineTransform(translationX: x + position.x, y: y + position.y)
            if case .ink(jitter: true) = style {
                transform = CGAffineTransform(translationX: 0, y: jitter.next(-0.8...0.8))
                    .rotated(by: jitter.next(-0.04...0.04))
                    .scaledBy(x: jitter.next(0.95...1.05), y: jitter.next(0.95...1.05))
                    .concatenating(transform)
            }
            guard let path = CTFontCreatePathForGlyph(runFont, glyph, &transform), !path.isEmpty else { continue }
            switch style {
            case .printed:
                out += "q \(colour) rg \(operators(contours(path).flatMap(\.elements))) f Q\n"
            case .ink:
                let parts = contours(path)
                let isHole = parts.map { part in parts.contains { $0.box != part.box && $0.box.contains(part.box) } }
                for (part, hole) in zip(parts, isHole) where !hole {
                    out += "q 1 J 1 j \(colour) rg \(operators(part.elements, dense: true)) f Q\n"
                }
                for (part, hole) in zip(parts, isHole) where hole {
                    out += "q 1 J 1 j 1 1 1 rg \(operators(part.elements, dense: true)) f Q\n"
                }
            }
        }
    }
    return out
}

/// A hand-drawn ▷ as a quick pen draws it: one round-capped stroke up
/// the left side, then a curve out to a point and back. Vision reads it
/// as "D" (measured: 4 of 4 items; a neat closed triangle was read as
/// "•", which would not exercise OCRHandDrawnBullets), as it reads the
/// real notes' ▷.
func drawnPointer(x: CGFloat, y: CGFloat, size: CGFloat) -> String {
    "q 1 J 1 j 2.4 w 0 0 0 RG \(x) \(y) m \(x) \(y + size) l "
        + "\(x + size * 0.5) \(y + size) \(x + size * 0.9) \(y + size * 0.6) \(x + size * 0.85) \(y + size / 2) c "
        + "\(x + size * 0.8) \(y + size * 0.3) \(x + size * 0.4) \(y) \(x) \(y) c S Q\n"
}

/// A hand-drawn dot bullet: a short round-capped stroke.
func drawnDot(x: CGFloat, y: CGFloat) -> String {
    "q 1 J 1 j 4 w 0 0 0 RG \(x) \(y) m \(x + 0.5) \(y + 0.3) l S Q\n"
}

@main
enum HandwritingFixture {
    static func main() {
        let samples = URL(fileURLWithPath: CommandLine.arguments[1])
        let hand = CTFontCreateWithName("Noteworthy-Bold" as CFString, 22, nil)
        let handTitle = CTFontCreateWithName("Noteworthy-Bold" as CFString, 30, nil)
        let printed = CTFontCreateWithName("Helvetica" as CFString, 16, nil)
        let black = "0 0 0", red = "0.85 0.1 0.1", blue = "0.1 0.25 0.85", green = "0.1 0.55 0.2"

        func page1(jitter: Bool) -> String {
            var j = Jitter()
            let ink = Style.ink(jitter: jitter)
            var page = outlined("Garden Planning", font: handTitle, x: 60, y: 700, colour: black, style: ink, jitter: &j)
            page += drawnDot(x: 64, y: 648) + outlined("Jobs for the spring:", font: hand, x: 78, y: 640, colour: black, style: ink, jitter: &j)
            for (index, item) in ["Seed trays by the window", "Bean poles along the fence",
                                  "Compost heap behind the shed", "Pruning the old apple tree"].enumerated() {
                let y = 590 - CGFloat(index) * 50
                page += drawnPointer(x: 96, y: y + 1, size: 15)
                page += outlined(item, font: hand, x: 122, y: y, colour: black, style: ink, jitter: &j)
            }
            page += drawnDot(x: 64, y: 388) + outlined("Water the young plants", font: hand, x: 78, y: 380, colour: black, style: ink, jitter: &j)
            page += outlined("early in the morning", font: hand, x: 78, y: 345, colour: black, style: ink, jitter: &j)
            return page
        }

        var j = Jitter(state: 7)
        var page2 = outlined("Soil and Weather", font: handTitle, x: 60, y: 700, colour: blue, style: .ink(jitter: true), jitter: &j)
        for (index, (line, colour)) in [("Dig the bed into halves", black), ("then rake each half level", black),
                                        ("and water the new rows", red)].enumerated() {
            page2 += outlined(line, font: hand, x: 60, y: 640 - CGFloat(index) * 40, colour: colour, style: .ink(jitter: true), jitter: &j)
        }
        page2 += outlined("Beds = 2 x 3 + 1", font: hand, x: 90, y: 500, colour: green, style: .ink(jitter: true), jitter: &j)
        page2 += outlined("Harvest comes in autumn", font: hand, x: 60, y: 440, colour: red, style: .ink(jitter: true), jitter: &j)

        var page3 = outlined("Printed notice converted to outlines", font: printed, x: 60, y: 700, colour: black, style: .printed, jitter: &j)
        for (index, line) in ["The library opens at nine every weekday", "Members may borrow twelve books at once",
                              "Late returns pay a small daily charge", "Study rooms are booked at the front desk"].enumerated() {
            page3 += outlined(line, font: printed, x: 60, y: 650 - CGFloat(index) * 30, colour: black, style: .printed, jitter: &j)
        }

        let pdf = PDFWriter()
        let catalog = pdf.reserve(), pages = pdf.reserve()
        var kids: [Int] = []
        for content in [page1(jitter: true), page2, page3, page1(jitter: false)] {
            let stream = contentStream(pdf, Array(content.utf8))
            kids.append(pdf.add("<< /Type /Page /Parent \(pages) 0 R /MediaBox [0 0 612 792] /Resources << >> /Contents \(stream) 0 R >>"))
        }
        pdf.set(pages, "<< /Type /Pages /Kids [\(references(kids))] /Count \(kids.count) >>")
        pdf.set(catalog, "<< /Type /Catalog /Pages \(pages) 0 R >>")
        pdf.write(root: catalog, to: samples.appendingPathComponent("handwriting.pdf"))
    }
}
