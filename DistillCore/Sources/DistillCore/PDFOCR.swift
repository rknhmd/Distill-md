//
//  PDFOCR.swift
//  DistillCore
//
//  On-device OCR of one PDF page, and the small data model the rest of
//  the OCR path works with: recognised lines with their positions, and
//  the page cut into blocks of plain lines and finished tables.
//
//  Two Vision requests, run on every OCR'd page:
//
//    • RecognizeTextRequest reads the page's text lines: the same request
//      and settings as 2.1.1.
//    • RecognizeDocumentsRequest (macOS 26+) runs alongside it, but only
//      to find tables. Tables that pass OCRTableGuards become Markdown
//      tables.
//
//  Why not take the lines from RecognizeDocumentsRequest as well? It
//  reads the same words (measured: word Dice 0.999 on a 22-page
//  document), but it can get into a state in which its text lines omit
//  every line it grouped into a list or a table. Seen in testing in
//  freshly built binaries on a busy Mac: the regression harness lost
//  textasimage.pdf's bullet items and numbered questions and read
//  ocrtables.pdf's cells wrong, while other builds of the same source
//  read every line. Reading the lines from RecognizeTextRequest doesn't
//  keep a build clear of it: a later fresh build, reading them there,
//  lost the same lines (and whole lines of ocrlineends.pdf). The state
//  can hold for a binary on every run (3 of 3, also under another file
//  name), or pass: one binary that failed while another job was using
//  Vision read every line 3 hours later. So when the harness loses
//  these lines, run it again on a quiet Mac, then on a fresh build,
//  before taking the loss for a regression. Reading the lines
//  separately also gives the lost-text guard (OCRTableGuards) an
//  independent reading to check Vision's cells against: a table missing
//  more than 15% of the words that reading finds inside it is rejected,
//  and its lines stay as plain text. (A smaller loss, one truncated
//  cell, still gets through.)
//
//  The two requests run concurrently. Measured on the 22-page document,
//  3 interleaved runs each: the document request alone (lines and
//  tables, the earlier design) took 7.5-8.2 s, the two requests one
//  after the other 11.3-11.5 s, the two concurrently 8.2 s.
//

import Foundation
import CoreGraphics
import PDFKit
import Vision

/// One line of text Vision recognised on the page.
nonisolated struct OCRLine: Sendable, Equatable {
    var text: String
    /// Where the line sits on the page, normalized to 0...1 on both axes
    /// with the origin at the BOTTOM-LEFT corner. That is Vision's own
    /// convention (and PDF's), so Vision's boxes are stored unchanged;
    /// the only conversion is to pixel rows when a cell is cropped out of
    /// the rendered image (OCRTableRefiner).
    var box: CGRect
    /// Vision's own outline of the line, which follows the text's slant
    /// (`box` is the upright rectangle around it). It tells a diagonal
    /// watermark from upright text (see OCRBox.angle). Nil for lines
    /// that don't come straight from Vision: text-layer lines added by
    /// OCRTextFusion, and table cells re-read by OCRTableRefiner.
    var outline: OCRLineOutline? = nil
}

/// Three corners of a recognised line's outline, normalized and
/// bottom-left-origin like OCRLine.box. The bottom edge runs along the
/// text's baseline; the left edge spans the height of its letters.
nonisolated struct OCRLineOutline: Sendable, Equatable {
    var bottomLeft: CGPoint
    var bottomRight: CGPoint
    var topLeft: CGPoint
}

/// A run of the page in reading order.
nonisolated enum OCRBlock: Sendable, Equatable {
    /// Ordinary lines, in Vision's reading order (except that a rejected
    /// form's lines are put row by row; see OCRTableSegmenter).
    case lines([OCRLine])
    /// An accepted table. `markdown` is the finished GitHub table; `box`
    /// is its outline (same coordinates as OCRLine.box); `lines` are the
    /// page lines the table replaced.
    case table(markdown: String, box: CGRect, lines: [OCRLine])
}

/// Everything OCR found on one page.
nonisolated struct OCRPage: Sendable, Equatable {
    /// Every recognised line, in Vision's reading order (table cells
    /// included; a rejected form's lines are put row by row).
    var lines: [OCRLine]
    /// The same page cut into blocks: each accepted table replaces the
    /// lines inside it, placed in reading order (OCRTableSegmenter).
    var blocks: [OCRBlock]

    /// All the text the page contributes: plain lines, and each table's
    /// cells. Independent of how the page is formatted, so
    /// PDFPageRoute.accepts can judge the OCR result by its words. A
    /// table counts through its Markdown: the "|" and "---" separators
    /// hold no letters, so they add no words.
    var fullText: String {
        blocks.map { block in
            switch block {
            case .lines(let lines):
                return lines.map(\.text).joined(separator: "\n")
            case .table(let markdown, _, _):
                return markdown
            }
        }
        .joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

nonisolated enum PDFOCR {

    /// Renders `page` and runs Vision on it. Returns an empty page if the
    /// page can't be rendered.
    static func recognize(_ page: PDFPage, settings: PDFRenderSettings = .ocr) async throws -> OCRPage {
        // autoreleasepool: drawing a page creates PDFKit/ObjC temporaries.
        guard let image = autoreleasepool(invoking: { PDFPageRenderer.render(page, settings: settings) }) else {
            return OCRPage(lines: [], blocks: [])
        }

        // A light-on-dark page is read a second time in negative (see
        // OCRDarkPage). Only for the grey render: other tones are
        // experiments, and their pixels mean something else.
        var negative: CGImage?
        if settings.tone == .colourAwareGray, OCRDarkPage.isDark(image) {
            negative = autoreleasepool {
                PDFPageRenderer.render(page, settings: PDFRenderSettings(
                    scale: settings.scale, maxDimension: settings.maxDimension, tone: .invertedLuma))
            }
        }
        return try await recognizeLinesAndTables(in: image, negative: negative)
    }

    // MARK: - Text

    /// The page's lines, in reading order, with Vision's confidence in
    /// each. The same request and settings as 2.1.1.
    private static func recognizeLines(in image: CGImage) async throws -> [OCRDarkPage.ScoredLine] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true

        // Vision runs on-device; observations arrive in reading order.
        let scored: [OCRDarkPage.ScoredLine] = try await request.perform(on: image).compactMap { observation in
            guard let line = OCRLine(observation), let best = observation.topCandidates(1).first else { return nil }
            return OCRDarkPage.ScoredLine(line: line, confidence: best.confidence)
        }

        // Vision's language model turns line-final commas into periods
        // and adds strokes that aren't there; the ink of this render
        // decides. Only the text changes, so each line keeps its score.
        let corrected = OCRLineEnds.corrected(scored.map(\.line), in: image)
        return zip(scored, corrected).map { OCRDarkPage.ScoredLine(line: $1, confidence: $0.confidence) }
    }

    // MARK: - Tables

    /// `negative`, when given, is the same page in negative: its lines
    /// are merged into the page's (OCRDarkPage.merged) before the tables
    /// are judged, so the lost-text guard sees them too.
    private static func recognizeLinesAndTables(in image: CGImage, negative: CGImage? = nil) async throws -> OCRPage {
        // The two requests don't depend on each other, so they run at the
        // same time (see the header for the timing): `async let` starts
        // the table request in a child task while this task reads the
        // lines, and `try await` collects its result. If reading the
        // lines throws, Swift cancels the child task before returning.
        async let pendingCandidates = tableCandidates(in: image)
        var scored = try await recognizeLines(in: image)
        if let negative {
            scored = OCRDarkPage.merged(scored, with: try await recognizeLines(in: negative))
        }
        var lines = scored.map(\.line)
        let candidates = try await pendingCandidates

        // Vision's tables are only candidates: a guard vetoes anything
        // that looks like a form, a list, a contents page, prose, or a
        // table Vision mis-split, and (the lost-text guard) any table
        // whose cells miss words that RecognizeTextRequest read inside
        // it (see OCRTableGuards). Survivors get their empty or doubtful
        // cells re-read, from one per-page budget.
        var refinementBudget = OCRTableRefiner.cellBudgetPerPage
        var accepted: [OCRTableGrid] = []
        for candidate in candidates {
            switch OCRTableGuards.rejection(for: candidate, pageLines: lines) {
            case nil:
                accepted.append(await OCRTableRefiner.refine(candidate, in: image, budget: &refinementBudget))
            case .formLabels:
                // A form stays plain lines, but RecognizeTextRequest reads
                // its label column, then its value column; read it across
                // instead, each label followed by its value.
                lines = OCRTableSegmenter.orderedByRows(lines, of: candidate)
            default:
                break
            }
        }
        return OCRPage(lines: lines, blocks: OCRTableSegmenter.segment(lines, tables: accepted))
    }

    /// The tables RecognizeDocumentsRequest detects on the page. Only its
    /// tables are used; its own text lines are ignored (see the header).
    /// Empty if the request fails: losing a page's tables beats losing
    /// the page.
    private static func tableCandidates(in image: CGImage) async throws -> [OCRTableGrid] {
        // Pinned to revision 1: the table guards' thresholds were measured
        // against this model, and a future revision should be measured
        // again before it's adopted. Language settings match
        // RecognizeTextRequest's above; barcodes are never wanted here.
        var request = RecognizeDocumentsRequest(.revision1)
        request.textRecognitionOptions.automaticallyDetectLanguage = true
        request.textRecognitionOptions.useLanguageCorrection = true
        request.barcodeDetectionOptions.enabled = false
        do {
            let observations = try await request.perform(on: image)
            return observations.flatMap { $0.document.tables.compactMap(OCRTableGrid.init) }
        } catch {
            // Vision reports a cancelled request as its own error, not as
            // CancellationError, so ask the task instead.
            if Task.isCancelled { throw CancellationError() }
            // Never seen in testing, but the document model could fail
            // to load on some Mac, or a future macOS could drop the
            // pinned revision 1. The page's lines come from the other
            // request, so only its tables are lost.
            return []
        }
    }
}

extension OCRLine {
    /// The observation's best reading, with its box. Nil when Vision
    /// offers no candidate string.
    init?(_ observation: RecognizedTextObservation) {
        guard let best = observation.topCandidates(1).first else { return nil }
        func point(_ corner: NormalizedPoint) -> CGPoint { CGPoint(x: corner.x, y: corner.y) }
        self.init(text: best.string, box: observation.boundingBox.cgRect,
                  outline: OCRLineOutline(bottomLeft: point(observation.bottomLeft),
                                          bottomRight: point(observation.bottomRight),
                                          topLeft: point(observation.topLeft)))
    }
}
