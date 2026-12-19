//
//  PDFImageCensus.swift
//  DistillCore
//
//  Walks one PDF page's content stream with CoreGraphics' CGPDFScanner
//  and records how the page paints images. No pixel data is decoded, so
//  it's cheap: under 1 ms for a typical page, 19 ms for the densest page
//  measured (a two-column cheat sheet).
//
//  It answers two questions:
//
//  1. "Are this page's words drawn as pictures?" (`glyphRunCount`)
//     Some producers draw every word run as a stencil image instead of
//     text — seen in the wild: Word exporting a document whose font
//     licence forbids embedding. Such a page has an almost empty text
//     layer (a page number, some bullets), so PDFConverter must OCR it
//     even though that layer is long enough to pass the length check.
//
//  2. "Is this image only decoration?" (`isPaintedOnlyAsArtifact`)
//     Tagged PDFs wrap page furniture (backgrounds, watermarks, rules)
//     in /Artifact marked content. PDFImageExtraction skips images that
//     are never painted as anything else.
//
//  Safety: the census runs on every text page, so a hostile file must
//  not be able to crash it or make it slow:
//    • image sizes come straight from the file and are never multiplied
//      unchecked (Swift traps on integer overflow, which would take the
//      whole app down);
//    • a Form XObject that invokes itself, directly or through another
//      form, is not entered again (ISO 32000 forbids such a loop; before
//      this check, a 2 KB file cost seconds per page);
//    • nesting, form expansions and the number of operators handled are
//      capped. A census that hits a cap is `isComplete == false`, and the
//      callers then fall back to 2.1.1's behaviour (keep the text layer,
//      keep the image);
//    • a malformed content stream simply stops the scan.
//

import Foundation
import CoreGraphics

nonisolated struct PDFImageCensus {

    // MARK: - Thresholds

    /// A stencil whose smaller painted side is taller than this fraction
    /// of the page is a picture or a scan, not a line of words. Measured:
    /// the word runs in the failing document are at most 29.8 pt tall
    /// (3.8% of the page); every fraction from 0.04 up gave the same
    /// results on the whole test set, so 0.08 leaves a 2x margin.
    static let maxGlyphRunHeightFraction: CGFloat = 0.08

    /// Word's pattern: a tiny solid-colour base image whose /SMask (or
    /// /Mask) carries the letter shapes. The failing document uses a 2x2
    /// base (4 px); 16 px allows for other small bases. A real picture
    /// is never this small.
    static let maxShapedFillBasePixels = 16
    /// ...and the mask must be a real shape: at least 8x8 (the same size
    /// PDFImageExtraction treats as "too small to be a picture")...
    static let minShapeMaskSide = 8
    /// ...with at least 16x the base's pixels, so a mask that merely
    /// matches a small icon's own size doesn't count. The measured word
    /// masks are 34x154 and up against a 4 px base (over 1,000x).
    static let minShapeMaskToBaseRatio = 16

    /// Form XObjects can nest and be invoked many times; these caps keep
    /// a hostile or broken file from making the scan explode. Real files
    /// measured use at most 2 forms per page, nested 1 deep.
    private static let maxFormDepth = 8
    private static let maxFormExpansionsPerPage = 1_000

    /// The census handles at most this many operators per page (only the
    /// ones it listens for: q, Q, cm, marked content, inline images and
    /// Do, forms included). Measured on the 13-document test set: the
    /// densest page is a handwritten sheet's ink strokes at 26,836, and
    /// a words-as-images page needs at most 768 (the failing document),
    /// so 250,000 is about 10x the densest real page. It bounds a
    /// hostile file's cost (2,000,000 "q" in 5 KB) and memory: each
    /// saved q state costs 48 bytes, so at most 12 MB.
    static let maxOperatorsPerPage = 250_000

    // MARK: - Results

    /// Number of stencil-like images painted at text-line size.
    private(set) var glyphRunCount = 0

    /// How many of those are line-shaped: at least
    /// `minLineShapedAspectRatio` times as long as they are tall, the
    /// shape of a run of words. Icons and checkboxes are about square.
    private(set) var lineShapedGlyphRunCount = 0

    /// See lineShapedGlyphRunCount. Measured on the two words-as-images
    /// documents (6,355 runs): 38-43% of runs are at least 4x as long as
    /// tall, from single long words to whole lines; a square icon is 1x.
    static let minLineShapedAspectRatio: CGFloat = 4

    /// False when the scan stopped at a cap (maxOperatorsPerPage, or the
    /// form depth or expansion cap): the counts then cover only part of
    /// the page, so callers must not act on them.
    private(set) var isComplete = true

    /// Image XObjects, identified by their stream reference, split by
    /// whether a paint happened inside /Artifact marked content. The
    /// references are only compared, never dereferenced, and are only
    /// meaningful for the CGPDFDocument that was scanned.
    private var paintedAsContent: Set<CGPDFStreamRef> = []
    private var paintedAsArtifact: Set<CGPDFStreamRef> = []

    /// True when every paint of this image on the page is inside
    /// /Artifact marked content. An image that is never painted at all
    /// returns false, so unused resources keep their old behaviour, and
    /// so does every image of an incomplete census (a content paint may
    /// lie in the part that wasn't scanned).
    func isPaintedOnlyAsArtifact(_ image: CGPDFStreamRef) -> Bool {
        isComplete && paintedAsArtifact.contains(image) && !paintedAsContent.contains(image)
    }

    // MARK: - Classification

    /// True for images that are shapes filled with a colour — the way
    /// text gets drawn as pictures:
    ///   • /ImageMask true (inline images spell it /IM), a 1-bit stencil
    ///   • a base image of at most `maxShapedFillBasePixels` whose /SMask
    ///     or /Mask is a real shape (see the thresholds above)
    /// PDFImageExtraction reuses this to skip such images explicitly.
    static func isStencilLike(_ image: CGPDFDictionaryRef) -> Bool {
        if isTrue(image, "ImageMask") || isTrue(image, "IM") { return true }

        var width = 0, height = 0
        CGPDFDictionaryGetInteger(image, "Width", &width)
        CGPDFDictionaryGetInteger(image, "Height", &height)
        // width × height ≤ maxShapedFillBasePixels, written so it can't
        // overflow: the sizes come from the file, and a hostile
        // /Width 4000000000 /Height 4000000000 would trap. (Dividing is
        // exact here: for positive integers, w·h ≤ n ⇔ h ≤ n / w.)
        guard width > 0, height > 0, width <= maxShapedFillBasePixels,
              height <= maxShapedFillBasePixels / width else { return false }

        for key in ["SMask", "Mask"] {
            // /Mask can also be a colour-key array; only a stream is a shape.
            var mask: CGPDFStreamRef?
            guard CGPDFDictionaryGetStream(image, key, &mask), let mask,
                  let maskDict = CGPDFStreamGetDictionary(mask) else { continue }
            var maskWidth = 0, maskHeight = 0
            CGPDFDictionaryGetInteger(maskDict, "Width", &maskWidth)
            CGPDFDictionaryGetInteger(maskDict, "Height", &maskHeight)
            guard maskWidth >= minShapeMaskSide, maskHeight >= minShapeMaskSide else { continue }
            // An area too big for an Int is certainly big enough. (The
            // right-hand side is at most 16 × 16, so it can't overflow.)
            let (maskArea, overflowed) = maskWidth.multipliedReportingOverflow(by: maskHeight)
            if overflowed || maskArea >= minShapeMaskToBaseRatio * width * height {
                return true
            }
        }
        return false
    }

    private static func isTrue(_ dict: CGPDFDictionaryRef, _ key: String) -> Bool {
        var value: CGPDFBoolean = 0
        return CGPDFDictionaryGetBoolean(dict, key, &value) && value != 0
    }

    // MARK: - Scanning

    /// Scans one page. Safe on any input: returns an empty census when
    /// the page has no height or the scanner can't be set up.
    static func scan(_ page: CGPDFPage) -> PDFImageCensus {
        let pageHeight = page.getBoxRect(.mediaBox).height
        guard pageHeight > 0, let table = makeOperatorTable() else { return PDFImageCensus() }
        defer { CGPDFOperatorTableRelease(table) }

        let state = ScanState(pageHeight: pageHeight, operatorTable: table)
        let stream = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(stream) }
        run(stream, state)
        state.census.isComplete = !state.isExhausted
        return state.census
    }

    /// Mutable state shared by the operator callbacks during one page
    /// scan. A class, because the C callbacks receive it as a raw
    /// pointer (see `run`) and must all see the same instance.
    private final class ScanState {
        let pageHeight: CGFloat
        let operatorTable: CGPDFOperatorTableRef
        var census = PDFImageCensus()

        /// Current transformation matrix, saved and restored by q / Q.
        var ctm = CGAffineTransform.identity
        var savedCTMs: [CGAffineTransform] = []

        /// One entry per open BMC/BDC: was it /Artifact? Plus a running
        /// count, so "are we inside an artifact" is O(1).
        var markedContentIsArtifact: [Bool] = []
        var artifactDepth = 0

        /// How deep the two stacks above were when the form being scanned
        /// started. A form's Q or EMC never pops below them: a renderer
        /// brackets every form in its own q…Q, so a form can't undo its
        /// caller's state, however broken it is. This also means a form
        /// is undone by trimming the stacks back, without copying them.
        var ctmFloor = 0
        var markedContentFloor = 0

        var formDepth = 0
        var formExpansions = 0
        /// The forms being scanned right now (the caller chain). A form
        /// found here again is invoking itself and is skipped. Stream
        /// references are stable within one CGPDFDocument.
        var formsInProgress: Set<CGPDFStreamRef> = []

        /// Operators handled so far, against maxOperatorsPerPage.
        var operatorCount = 0
        /// Set once a cap is hit; from then on every callback returns at
        /// once, so the rest of the page costs only Quartz's parsing.
        var isExhausted = false

        init(pageHeight: CGFloat, operatorTable: CGPDFOperatorTableRef) {
            self.pageHeight = pageHeight
            self.operatorTable = operatorTable
        }

        /// Called first by every callback: counts the operator and says
        /// whether to handle it.
        func admit() -> Bool {
            guard !isExhausted else { return false }
            operatorCount += 1
            if operatorCount > PDFImageCensus.maxOperatorsPerPage { isExhausted = true }
            return !isExhausted
        }

        /// An image fills the unit square mapped through the CTM. Its
        /// smaller painted side approximates the height of a text line.
        func notePaintedStencil() {
            let painted = CGRect(x: 0, y: 0, width: 1, height: 1).applying(ctm)
            let shorter = min(painted.width, painted.height), longer = max(painted.width, painted.height)
            if shorter <= pageHeight * PDFImageCensus.maxGlyphRunHeightFraction {
                census.glyphRunCount += 1
                if longer >= PDFImageCensus.minLineShapedAspectRatio * shorter {
                    census.lineShapedGlyphRunCount += 1
                }
            }
        }

        func notePaintedImage(_ image: CGPDFStreamRef) {
            if artifactDepth > 0 {
                census.paintedAsArtifact.insert(image)
            } else {
                census.paintedAsContent.insert(image)
            }
        }

        func saveGraphicsState() {
            savedCTMs.append(ctm)
        }

        func restoreGraphicsState() {
            // An unbalanced Q in a broken file is ignored.
            guard savedCTMs.count > ctmFloor, let saved = savedCTMs.popLast() else { return }
            ctm = saved
        }

        func beginMarkedContent(isArtifact: Bool) {
            markedContentIsArtifact.append(isArtifact)
            if isArtifact { artifactDepth += 1 }
        }

        func endMarkedContent() {
            // An unbalanced EMC in a broken file is ignored.
            guard markedContentIsArtifact.count > markedContentFloor else { return }
            if markedContentIsArtifact.removeLast() { artifactDepth -= 1 }
        }
    }

    /// Runs the scanner over one content stream (the page's, or a Form
    /// XObject's). The state is handed to the C callbacks as an unretained
    /// pointer; `withExtendedLifetime` guarantees the object outlives the
    /// synchronous scan, and the pointer never escapes it.
    private static func run(_ stream: CGPDFContentStreamRef, _ state: ScanState) {
        withExtendedLifetime(state) {
            let info = Unmanaged.passUnretained(state).toOpaque()
            let scanner = CGPDFScannerCreate(stream, state.operatorTable, info)
            defer { CGPDFScannerRelease(scanner) }
            // false means the content was malformed; whatever was counted
            // before the error stands.
            _ = CGPDFScannerScan(scanner)
        }
    }

    /// Recovers the ScanState inside a callback, or nil when the callback
    /// should do nothing (no state, or the operator budget is spent).
    private static func state(from info: UnsafeMutableRawPointer?) -> ScanState? {
        guard let info else { return nil }
        let state = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
        return state.admit() ? state : nil
    }

    /// CGPDFScanner pops operands from the top of the stack, so the last
    /// operand written comes off first: `a b c d e f cm` pops f first.
    private static func popMatrix(_ scanner: CGPDFScannerRef) -> CGAffineTransform? {
        var m = [CGPDFReal](repeating: 0, count: 6)
        for index in (0..<6).reversed() {
            guard CGPDFScannerPopNumber(scanner, &m[index]) else { return nil }
        }
        return CGAffineTransform(a: m[0], b: m[1], c: m[2], d: m[3], tx: m[4], ty: m[5])
    }

    /// The callbacks are C function pointers, so they can't capture
    /// anything: all state travels through `info`, and helpers are
    /// reached through the type name.
    private static func makeOperatorTable() -> CGPDFOperatorTableRef? {
        guard let table = CGPDFOperatorTableCreate() else { return nil }

        // q / Q / cm: track the CTM so painted sizes are known.
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            PDFImageCensus.state(from: info)?.saveGraphicsState()
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            PDFImageCensus.state(from: info)?.restoreGraphicsState()
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            guard let state = PDFImageCensus.state(from: info),
                  let matrix = PDFImageCensus.popMatrix(scanner) else { return }
            state.ctm = matrix.concatenating(state.ctm)
        }

        // Marked content: `/Tag BMC` and `/Tag <<props>> BDC` open a
        // section, EMC closes it.
        CGPDFOperatorTableSetCallback(table, "BMC") { scanner, info in
            guard let state = PDFImageCensus.state(from: info) else { return }
            var tag: UnsafePointer<CChar>?
            let isArtifact = CGPDFScannerPopName(scanner, &tag) && tag.map { String(cString: $0) } == "Artifact"
            state.beginMarkedContent(isArtifact: isArtifact)
        }
        CGPDFOperatorTableSetCallback(table, "BDC") { scanner, info in
            guard let state = PDFImageCensus.state(from: info) else { return }
            var properties: CGPDFObjectRef?
            var tag: UnsafePointer<CChar>?
            // Properties (dictionary or name) are on top; the tag is below.
            let isArtifact = CGPDFScannerPopObject(scanner, &properties)
                && CGPDFScannerPopName(scanner, &tag)
                && tag.map { String(cString: $0) } == "Artifact"
            state.beginMarkedContent(isArtifact: isArtifact)
        }
        CGPDFOperatorTableSetCallback(table, "EMC") { _, info in
            PDFImageCensus.state(from: info)?.endMarkedContent()
        }

        // Inline images (BI … ID … EI): Quartz parses the image itself and
        // hands it over as a stream operand at EI; BI never fires.
        // (Verified on macOS 26.) Inline images aren't resources, so they
        // only matter for the glyph-run count.
        CGPDFOperatorTableSetCallback(table, "EI") { scanner, info in
            var stream: CGPDFStreamRef?
            guard let state = PDFImageCensus.state(from: info),
                  CGPDFScannerPopStream(scanner, &stream), let stream,
                  let dict = CGPDFStreamGetDictionary(stream),
                  PDFImageCensus.isStencilLike(dict) else { return }
            state.notePaintedStencil()
        }

        // `/Name Do` paints an XObject: an image, or a Form (a nested
        // content stream with its own resources and matrix).
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            guard let state = PDFImageCensus.state(from: info) else { return }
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
                state.notePaintedImage(stream)
                if PDFImageCensus.isStencilLike(dict) { state.notePaintedStencil() }
            case "Form":
                PDFImageCensus.scanForm(stream, dict: dict, parent: content, state: state)
            default:
                break
            }
        }
        return table
    }

    /// Scans a Form XObject's content in place, as the renderer would:
    /// under its /Matrix, inheriting the current CTM and marked content,
    /// then restores everything so the form can't leak state outward.
    private static func scanForm(
        _ form: CGPDFStreamRef,
        dict: CGPDFDictionaryRef,
        parent: CGPDFContentStreamRef,
        state: ScanState
    ) {
        // A form already being scanned is invoking itself, which the PDF
        // standard forbids: skip the loop. The rest of the page is still
        // scanned, so the census stays complete.
        guard !state.formsInProgress.contains(form) else { return }
        guard state.formDepth < maxFormDepth, state.formExpansions < maxFormExpansionsPerPage else {
            state.isExhausted = true
            return
        }
        state.formExpansions += 1

        // Enter the form: its stacks start where the caller's are now.
        let saved = (ctm: state.ctm, artifactDepth: state.artifactDepth,
                     ctmFloor: state.ctmFloor, markedContentFloor: state.markedContentFloor)
        state.ctmFloor = state.savedCTMs.count
        state.markedContentFloor = state.markedContentIsArtifact.count
        state.formsInProgress.insert(form)
        state.formDepth += 1
        defer {
            // Leave it: drop whatever the form left open, restore the rest.
            state.formDepth -= 1
            state.formsInProgress.remove(form)
            state.savedCTMs.removeLast(state.savedCTMs.count - state.ctmFloor)
            state.markedContentIsArtifact.removeLast(state.markedContentIsArtifact.count - state.markedContentFloor)
            state.ctm = saved.ctm
            state.artifactDepth = saved.artifactDepth
            state.ctmFloor = saved.ctmFloor
            state.markedContentFloor = saved.markedContentFloor
        }

        var matrix: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(dict, "Matrix", &matrix), let matrix, CGPDFArrayGetCount(matrix) == 6 {
            var m = [CGPDFReal](repeating: 0, count: 6)
            for index in 0..<6 { _ = CGPDFArrayGetNumber(matrix, index, &m[index]) }
            let formMatrix = CGAffineTransform(a: m[0], b: m[1], c: m[2], d: m[3], tx: m[4], ty: m[5])
            state.ctm = formMatrix.concatenating(state.ctm)
        }

        // A form without /Resources: pass its own dictionary; lookups
        // that miss there fall back to the parent stream's resources.
        var resources: CGPDFDictionaryRef?
        _ = CGPDFDictionaryGetDictionary(dict, "Resources", &resources)
        let formContent = CGPDFContentStreamCreateWithStream(form, resources ?? dict, parent)
        defer { CGPDFContentStreamRelease(formContent) }
        run(formContent, state)
    }
}
