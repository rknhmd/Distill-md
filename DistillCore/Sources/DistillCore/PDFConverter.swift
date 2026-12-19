//
//  PDFConverter.swift
//  Distill
//
//  Extracts the text layer from PDFs using PDFKit. Pages without a
//  usable text layer (scans, exported images, words painted as images)
//  fall back to on-device OCR with the Vision framework — per page, so a
//  mixed document keeps its real text and only OCRs the pages that need
//  it. PDFPageRoute makes that per-page decision; PDFOCR renders the
//  page and runs Vision, which also finds tables; OCRLayout
//  rebuilds paragraphs, headings and lists on the OCR'd pages once the
//  whole document has been read. PDFInkCensus spots OCR'd pages that are
//  handwriting drawn as vector ink: their hand-drawn bullets are read by
//  geometry.
//

import Foundation
import PDFKit

nonisolated struct PDFConverter: MarkdownConverting {

    func convert(fileAt url: URL, options: ConversionOptions) async throws -> ConversionResult {
        guard let document = PDFDocument(url: url) else {
            throw ConversionError.fileUnreadable
        }
        guard !document.isLocked else {
            throw ConversionError.pdfPasswordProtected
        }

        // Image extraction goes through CoreGraphics' PDF object model
        // (PDFKit doesn't expose XObjects).
        let collector = options.extractImages ? AssetCollector() : nil
        let cgDocument = options.extractImages ? CGPDFDocument(url as CFURL) : nil

        var pageTexts: [String] = []
        // OCR'd pages wait for the layout pass, which needs every OCR'd
        // page before it can lay out any (running footers and page
        // numbers are found by comparing pages). `ocrSlots[i]` is the
        // index in pageTexts that ocrPages[i]'s Markdown goes to.
        var ocrPages: [OCRLayoutPage] = []
        var ocrSlots: [Int] = []
        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else { continue }

            // autoreleasepool keeps PDFKit's Objective-C allocations from
            // piling up across a large document. (Only around the sync
            // part — `await` can't happen inside it.)
            // Two-column pages read left-column-then-right when the
            // geometry is unambiguous; otherwise the raw extraction order.
            let layerText = autoreleasepool {
                Self.cleanPageText(PDFColumnLayout.reorderedText(for: page) ?? page.string ?? "")
            }
            let route = PDFPageRoute.choose(layerText: layerText, page: page)
            if route == .textLayer {
                pageTexts.append(layerText)
                continue
            }
            // When aligning images per page, hold the slot even if the
            // page yields no text below.
            defer {
                if collector != nil && pageTexts.count == pageIndex {
                    pageTexts.append("")
                }
            }

            // The words aren't in the text layer — OCR the rendered page.
            // The route judges the OCR result by its words (lines and
            // table cells), not by how the page is formatted.
            let ocrPage = try? await PDFOCR.recognize(page)
            if let ocrPage, route.accepts(ocrText: ocrPage.fullText) {
                if OCRLayout.isEnabled {
                    let size = PDFPageRenderer.renderedSize(of: page)
                    // Handwriting? Judged from the content stream (a few
                    // ms; only for pages whose OCR text is kept).
                    let isHandwritten = autoreleasepool {
                        page.pageRef.map { PDFInkCensus.scan($0).isHandwritten } ?? false
                    }
                    ocrPages.append(OCRLayoutPage(
                        number: pageIndex + 1, size: size,
                        blocks: OCRTextFusion.fuse(ocrPage, with: page, renderedSize: size),
                        figureBoxes: OCRFigureLayout.isEnabled
                            ? OCRTextFusion.figureBoxes(of: page, renderedSize: size) : [],
                        isHandwritten: isHandwritten
                    ))
                    ocrSlots.append(pageTexts.count)
                    pageTexts.append("")          // filled in after the loop
                } else {
                    pageTexts.append(Self.markdown(for: ocrPage))
                }
            } else if !layerText.isEmpty {
                pageTexts.append(layerText)   // keep the few real glyphs
            }
        }

        // Lay out the OCR'd pages. Not through cleanPageText: it trims
        // each line, which would strip the list indentation. (A page can
        // come back empty: a paragraph or list that continues from the
        // page before is written out whole on that page.)
        for (slot, markdown) in zip(ocrSlots, OCRLayout.markdown(for: ocrPages)) {
            pageTexts[slot] = markdown
        }

        // Per the brief: page images are appended after each page's text
        // (exact in-text position isn't recoverable from PDF structure).
        if let collector, let cgDocument {
            for pageIndex in 0..<document.pageCount {
                let links = PDFImageExtraction
                    .images(inPageAt: pageIndex + 1, of: cgDocument)
                    .map { collector.register(data: $0.data, preferredExtension: $0.fileExtension) }
                    .map { AssetCollector.placeholderLink(for: $0) }
                guard !links.isEmpty else { continue }
                let block = links.joined(separator: "\n\n")
                if pageIndex < pageTexts.count {
                    pageTexts[pageIndex] += "\n\n" + block
                } else {
                    pageTexts.append(block)
                }
            }
        }

        let nonEmptyPages = pageTexts.filter { !$0.isEmpty }
        guard !nonEmptyPages.isEmpty else {
            throw ConversionError.pdfHasNoTextLayer
        }
        return ConversionResult(
            markdown: nonEmptyPages.joined(separator: "\n\n") + "\n",
            unitCount: document.pageCount,
            unitLabel: "pages",
            assets: collector?.assets ?? []
        )
    }

    // MARK: - OCR output

    /// An OCR'd page as Markdown without the layout pass (used only when
    /// OCRLayout.isEnabled is off). Plain lines come out one per line, as
    /// in 2.1.1 (through cleanPageText); each table is a Markdown table
    /// with a blank line before and after it, which Markdown needs to see
    /// a table rather than a paragraph.
    static func markdown(for ocrPage: OCRPage) -> String {
        ocrPage.blocks
            .map { block in
                switch block {
                case .lines(let lines):
                    return cleanPageText(lines.map(\.text).joined(separator: "\n"))
                case .table(let markdown, _, _):
                    return markdown
                }
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    // MARK: - Cleanup

    /// PDF text extraction tends to leave odd spacing behind. Keep the
    /// cleanup conservative: trim line edges and collapse blank-line runs;
    /// never touch spacing *within* a line (it may be meaningful).
    /// Used for text-layer text, and for OCR text only when it skips the
    /// layout pass (see markdown(for:)): the layout pass's output must
    /// not go through it, since trimming would strip list indentation.
    static func cleanPageText(_ text: String) -> String {
        let lines = removingObjectReplacementCharacters(text)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }

        var cleaned: [String] = []
        var blankRun = 0
        for line in lines {
            if line.isEmpty {
                blankRun += 1
                if blankRun <= 1 { cleaned.append(line) }
            } else {
                blankRun = 0
                cleaned.append(line)
            }
        }
        while cleaned.first?.isEmpty == true { cleaned.removeFirst() }
        while cleaned.last?.isEmpty == true { cleaned.removeLast() }
        return cleaned.joined(separator: "\n")
    }

    /// PDFKit's page.string puts one U+FFFC (OBJECT REPLACEMENT
    /// CHARACTER, the slot of an NSTextAttachment) wherever a tagged
    /// PDF's /Figure paints an image. It never carries text. Left in, it
    /// leaked into the Markdown and padded near-empty pages past the
    /// length check (measured: a page holding "8" plus five U+FFFC
    /// skipped OCR). Removed before the line split, so a line that held
    /// only U+FFFC collapses like any other blank line.
    ///
    /// Only U+FFFC: U+FFFD and private-use characters stay, because some
    /// fonts map real glyphs there (a formula sheet in the test set draws
    /// its tall brackets from U+F8EE-U+F8FB).
    ///
    /// Also used by the OCR layout pass (OCRBox, OCRTextFusion), whose
    /// output never goes through cleanPageText.
    static func removingObjectReplacementCharacters(_ text: String) -> String {
        let objectReplacement: Unicode.Scalar = "\u{FFFC}"
        guard text.unicodeScalars.contains(objectReplacement) else { return text }
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: text.unicodeScalars.lazy.filter { $0 != objectReplacement })
        return String(kept)
    }
}
