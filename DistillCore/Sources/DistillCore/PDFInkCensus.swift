//
//  PDFInkCensus.swift
//  DistillCore
//
//  Answers one question about a page that is about to be OCR'd: is it
//  handwriting drawn as vector ink? Note-taking apps export a page of
//  pen strokes with no text layer and no images: every stroke is its
//  own path, usually a filled outline of the pen's ribbon (one closed
//  subpath built from dozens of curve segments), sometimes a stroked
//  centre line with round caps.
//
//  PDFConverter uses the answer to switch on what only helps
//  handwriting: hand-drawn bullets read by geometry (OCRHandDrawnBullets).
//  Printed pages, scans and word-image pages must never get it, so the
//  census must not mistake them for ink.
//
//  Measured (2026-12): 66 of 67 pages of three handwritten lecture PDFs
//  are ink; the 67th is mostly a pasted screenshot (an image over 79% of
//  the page). No page of the regression harness, the two word-image
//  consultation documents, a pandoc/Chrome PDF, or 36,598 pages of other
//  local PDFs (6,360 of them without a text layer) is. The hardest
//  negative, a 15-page document whose printed text was converted to
//  vector outlines (no text layer, no images, every glyph a filled
//  curve), fails two tests with room to spare:
//    • ink share: 0.40-0.54 of its paths look like ink strokes (letters
//      with holes and straight-edged letters don't); ink pages 0.82-0.95;
//    • repetition: 0.91-0.99 of its ink-like paths share their exact
//      shape with 2+ others (every "e" is the same outline); ink pages
//      0.00-0.15 (a page painted twice repeats each stroke once).
//
//  Cost: one walk of the content stream, about 4 ms on an ink page (at
//  most 5 ms, for 52,000 path operators) and under 1 ms on others,
//  against 200-250 ms to OCR an ink page.
//
//  Safety, as in PDFImageCensus: operators, form nesting and form
//  expansions are capped, a form that invokes itself is skipped, and a
//  scan that hits a cap answers "not handwritten".
//

import Foundation
import CoreGraphics

nonisolated struct PDFInkCensus {

    // MARK: - Thresholds

    /// A filled path is an ink stroke when it is ONE closed subpath of at
    /// least this many segments, at least half of them curves. Measured:
    /// the lecture pages' strokes have a median of 20-50 segments; a
    /// glyph outline's single contour is often 12-30, which the share
    /// and repetition tests below catch.
    static let minimumFilledInkSegments = 12
    /// A stroked path is ink when it has round caps (pens are round) and
    /// at least this many segments. (None in the measured documents,
    /// whose app fills its strokes; kept for apps that stroke a centre
    /// line.)
    static let minimumStrokedInkSegments = 4
    /// At least this many ink paths: a few handwritten words. The
    /// sparsest measured page has 64.
    static let minimumInkPaths = 30
    /// Ink paths must be at least this share of all painted paths
    /// (measured: ink pages 0.82-0.95, outlined print 0.40-0.54). A
    /// decorative display face whose letters are single curved outlines,
    /// set line by line at different sizes (an invitation: too few
    /// repeats for the test below), measured 0.71: of 136 installed font
    /// families in three outlined layouts, the only one that passed both
    /// tests at 0.7.
    static let minimumInkShare = 0.75
    /// Of the ink paths, fewer than this share may repeat a shape (same
    /// segment count, width and height to 0.1 pt) three or more times on
    /// the page (measured: ink 0.00-0.15, outlined print 0.91-0.99).
    static let maximumRepeatedShare = 0.5
    static let repeatedShapeMinimumCount = 3
    /// An image painted over more than this share of the page makes it a
    /// scan or a screenshot, not ink.
    static let maximumImageAreaFraction: CGFloat = 0.25

    /// Caps (see PDFImageCensus): every operator listened to counts.
    /// The densest ink page measured has about 52,000.
    static let maxOperatorsPerPage = 250_000
    private static let maxFormDepth = 8
    private static let maxFormExpansionsPerPage = 1_000

    // MARK: - Results

    private(set) var paintedPaths = 0
    private(set) var inkPaths = 0
    /// Ink paths whose shape occurs `repeatedShapeMinimumCount`+ times.
    private(set) var repeatedInkPaths = 0
    private(set) var largestImageFraction: CGFloat = 0
    private(set) var isComplete = true

    /// The verdict (see the thresholds).
    var isHandwritten: Bool {
        isComplete
            && largestImageFraction <= Self.maximumImageAreaFraction
            && inkPaths >= Self.minimumInkPaths
            && Double(inkPaths) >= Self.minimumInkShare * Double(paintedPaths)
            && Double(repeatedInkPaths) < Self.maximumRepeatedShare * Double(inkPaths)
    }

    // MARK: - Scanning

    static func scan(_ page: CGPDFPage) -> PDFInkCensus {
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0, let table = makeOperatorTable() else { return PDFInkCensus() }
        defer { CGPDFOperatorTableRelease(table) }

        let state = ScanState(pageArea: box.width * box.height, operatorTable: table)
        let stream = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(stream) }
        run(stream, state)

        var census = PDFInkCensus()
        census.isComplete = !state.isExhausted
        census.paintedPaths = state.paintedPaths
        census.inkPaths = state.inkShapes.count
        census.repeatedInkPaths = state.inkShapes.filter {
            state.shapeCounts[$0, default: 0] >= repeatedShapeMinimumCount
        }.count
        census.largestImageFraction = state.largestImageFraction
        return census
    }

    /// A path's shape, for the repetition test: segment count and the
    /// size of its bounding box in its own coordinates (to 0.1 pt).
    private struct Shape: Hashable {
        var segments: Int
        var width: Int
        var height: Int
    }

    /// Mutable state shared by the C callbacks (see PDFImageCensus.ScanState).
    private final class ScanState {
        let pageArea: CGFloat
        let operatorTable: CGPDFOperatorTableRef

        // Graphics state that matters here: the CTM (image areas) and the
        // line cap (round pens), saved and restored by q / Q.
        var ctm = CGAffineTransform.identity
        var lineCap = 0
        var saved: [(CGAffineTransform, Int)] = []
        var savedFloor = 0

        // The path being built since the last painting operator.
        var subpaths = 0
        var segments = 0
        var curves = 0
        /// The path's bounding box in its own coordinates (end points only).
        var minX = CGFloat.infinity, minY = CGFloat.infinity
        var maxX = -CGFloat.infinity, maxY = -CGFloat.infinity

        var paintedPaths = 0
        var inkShapes: [Shape] = []
        var shapeCounts: [Shape: Int] = [:]
        var largestImageFraction: CGFloat = 0

        var formDepth = 0
        var formExpansions = 0
        var formsInProgress: Set<CGPDFStreamRef> = []
        var operatorCount = 0
        var isExhausted = false

        init(pageArea: CGFloat, operatorTable: CGPDFOperatorTableRef) {
            self.pageArea = pageArea
            self.operatorTable = operatorTable
        }

        func admit() -> Bool {
            guard !isExhausted else { return false }
            operatorCount += 1
            if operatorCount > PDFInkCensus.maxOperatorsPerPage { isExhausted = true }
            return !isExhausted
        }

        func addPoint(_ x: CGFloat, _ y: CGFloat) {
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
        }

        /// A painting operator ends the path: is it an ink stroke?
        func paint(stroked: Bool, filled: Bool) {
            paintedPaths += 1
            // Tenths of a point; an empty path (or absurd coordinates in a
            // broken file) counts as size 0 rather than trapping in Int().
            func tenths(_ extent: CGFloat) -> Int {
                extent.isFinite && extent >= 0 && extent < 1e9 ? Int((extent * 10).rounded()) : 0
            }
            let shape = Shape(segments: segments, width: tenths(maxX - minX), height: tenths(maxY - minY))
            shapeCounts[shape, default: 0] += 1
            let isFilledInk = filled && subpaths == 1
                && segments >= PDFInkCensus.minimumFilledInkSegments && 2 * curves >= segments
            let isStrokedInk = stroked && lineCap == 1 && segments >= PDFInkCensus.minimumStrokedInkSegments
            if isFilledInk || isStrokedInk { inkShapes.append(shape) }
            discardPath()
        }

        func discardPath() {
            subpaths = 0
            segments = 0
            curves = 0
            minX = .infinity; minY = .infinity
            maxX = -.infinity; maxY = -.infinity
        }

        /// An image fills the unit square mapped through the CTM.
        func noteImage() {
            let painted = CGRect(x: 0, y: 0, width: 1, height: 1).applying(ctm)
            largestImageFraction = max(largestImageFraction, painted.width * painted.height / pageArea)
        }
    }

    private static func run(_ stream: CGPDFContentStreamRef, _ state: ScanState) {
        withExtendedLifetime(state) {
            let info = Unmanaged.passUnretained(state).toOpaque()
            let scanner = CGPDFScannerCreate(stream, state.operatorTable, info)
            defer { CGPDFScannerRelease(scanner) }
            _ = CGPDFScannerScan(scanner)
        }
    }

    private static func state(from info: UnsafeMutableRawPointer?) -> ScanState? {
        guard let info else { return nil }
        let state = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
        return state.admit() ? state : nil
    }

    /// Pops `count` numbers; operands come off the stack last-first, so
    /// they are stored back to front. Nil if any is missing.
    private static func popNumbers(_ scanner: CGPDFScannerRef, _ count: Int) -> [CGFloat]? {
        var numbers = [CGPDFReal](repeating: 0, count: count)
        for index in (0..<count).reversed() {
            guard CGPDFScannerPopNumber(scanner, &numbers[index]) else { return nil }
        }
        return numbers
    }

    private static func makeOperatorTable() -> CGPDFOperatorTableRef? {
        guard let table = CGPDFOperatorTableCreate() else { return nil }

        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            guard let state = PDFInkCensus.state(from: info) else { return }
            state.saved.append((state.ctm, state.lineCap))
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            guard let state = PDFInkCensus.state(from: info),
                  state.saved.count > state.savedFloor, let last = state.saved.popLast() else { return }
            (state.ctm, state.lineCap) = last
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            guard let state = PDFInkCensus.state(from: info),
                  let m = PDFInkCensus.popNumbers(scanner, 6) else { return }
            state.ctm = CGAffineTransform(a: m[0], b: m[1], c: m[2], d: m[3], tx: m[4], ty: m[5])
                .concatenating(state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "J") { scanner, info in
            // A number, not an integer: some writers put "1.0 J".
            var cap: CGPDFReal = 0
            guard let state = PDFInkCensus.state(from: info), CGPDFScannerPopNumber(scanner, &cap) else { return }
            state.lineCap = cap == 1 ? 1 : 0
        }

        // Path construction. Only the end point of each segment goes into
        // the bounds: enough to tell one glyph's outline from another's.
        CGPDFOperatorTableSetCallback(table, "m") { scanner, info in
            guard let state = PDFInkCensus.state(from: info) else { return }
            state.subpaths += 1
            if let p = PDFInkCensus.popNumbers(scanner, 2) { state.addPoint(p[0], p[1]) }
        }
        CGPDFOperatorTableSetCallback(table, "l") { scanner, info in
            guard let state = PDFInkCensus.state(from: info) else { return }
            state.segments += 1
            if let p = PDFInkCensus.popNumbers(scanner, 2) { state.addPoint(p[0], p[1]) }
        }
        CGPDFOperatorTableSetCallback(table, "c") { scanner, info in
            guard let state = PDFInkCensus.state(from: info) else { return }
            state.segments += 1
            state.curves += 1
            if let p = PDFInkCensus.popNumbers(scanner, 6) { state.addPoint(p[4], p[5]) }
        }
        for name in ["v", "y"] {
            CGPDFOperatorTableSetCallback(table, name) { scanner, info in
                guard let state = PDFInkCensus.state(from: info) else { return }
                state.segments += 1
                state.curves += 1
                if let p = PDFInkCensus.popNumbers(scanner, 4) { state.addPoint(p[2], p[3]) }
            }
        }
        CGPDFOperatorTableSetCallback(table, "re") { scanner, info in
            guard let state = PDFInkCensus.state(from: info) else { return }
            state.subpaths += 1
            state.segments += 4
            if let r = PDFInkCensus.popNumbers(scanner, 4) {
                state.addPoint(r[0], r[1])
                state.addPoint(r[0] + r[2], r[1] + r[3])
            }
        }

        // Painting ends the path; "n" ends it unpainted (a clip).
        for name in ["S", "s"] {
            CGPDFOperatorTableSetCallback(table, name) { _, info in
                PDFInkCensus.state(from: info)?.paint(stroked: true, filled: false)
            }
        }
        for name in ["f", "F", "f*"] {
            CGPDFOperatorTableSetCallback(table, name) { _, info in
                PDFInkCensus.state(from: info)?.paint(stroked: false, filled: true)
            }
        }
        for name in ["B", "B*", "b", "b*"] {
            CGPDFOperatorTableSetCallback(table, name) { _, info in
                PDFInkCensus.state(from: info)?.paint(stroked: true, filled: true)
            }
        }
        CGPDFOperatorTableSetCallback(table, "n") { _, info in
            PDFInkCensus.state(from: info)?.discardPath()
        }

        // Images: inline (EI) or XObjects (Do), whose Forms are entered.
        CGPDFOperatorTableSetCallback(table, "EI") { _, info in
            PDFInkCensus.state(from: info)?.noteImage()
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            guard let state = PDFInkCensus.state(from: info) else { return }
            var name: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(scanner, &name), let name else { return }
            let content = CGPDFScannerGetContentStream(scanner)
            var stream: CGPDFStreamRef?
            var subtype: UnsafePointer<CChar>?
            guard let object = CGPDFContentStreamGetResource(content, "XObject", name),
                  CGPDFObjectGetValue(object, .stream, &stream), let stream,
                  let dict = CGPDFStreamGetDictionary(stream),
                  CGPDFDictionaryGetName(dict, "Subtype", &subtype), let subtype else { return }
            switch String(cString: subtype) {
            case "Image":
                state.noteImage()
            case "Form":
                PDFInkCensus.scanForm(stream, dict: dict, parent: content, state: state)
            default:
                break
            }
        }
        return table
    }

    /// Scans a Form XObject in place under its /Matrix, then restores the
    /// caller's graphics state (see PDFImageCensus.scanForm).
    private static func scanForm(_ form: CGPDFStreamRef, dict: CGPDFDictionaryRef,
                                 parent: CGPDFContentStreamRef, state: ScanState) {
        guard !state.formsInProgress.contains(form) else { return }
        guard state.formDepth < maxFormDepth, state.formExpansions < maxFormExpansionsPerPage else {
            state.isExhausted = true
            return
        }
        state.formExpansions += 1

        let saved = (ctm: state.ctm, lineCap: state.lineCap, floor: state.savedFloor)
        state.savedFloor = state.saved.count
        state.formsInProgress.insert(form)
        state.formDepth += 1
        defer {
            state.formDepth -= 1
            state.formsInProgress.remove(form)
            state.saved.removeLast(state.saved.count - state.savedFloor)
            (state.ctm, state.lineCap, state.savedFloor) = (saved.ctm, saved.lineCap, saved.floor)
            state.discardPath()
        }

        var matrix: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(dict, "Matrix", &matrix), let matrix, CGPDFArrayGetCount(matrix) == 6 {
            var m = [CGPDFReal](repeating: 0, count: 6)
            for index in 0..<6 { _ = CGPDFArrayGetNumber(matrix, index, &m[index]) }
            state.ctm = CGAffineTransform(a: m[0], b: m[1], c: m[2], d: m[3], tx: m[4], ty: m[5])
                .concatenating(state.ctm)
        }
        var resources: CGPDFDictionaryRef?
        _ = CGPDFDictionaryGetDictionary(dict, "Resources", &resources)
        let formContent = CGPDFContentStreamCreateWithStream(form, resources ?? dict, parent)
        defer { CGPDFContentStreamRelease(formContent) }
        run(formContent, state)
    }
}
