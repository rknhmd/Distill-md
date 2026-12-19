//
//  OCRPageOrientation.swift
//  DistillCore
//
//  Turns OCR'd pages whose text runs sideways or upside down upright,
//  before the layout pass (OCRLayout) looks at them.
//
//  Vision reads text in any direction, but it reports each line's box in
//  the page's own frame. On a landscape scan stored sideways on a
//  portrait page (ordinary scanner output), or on an upright scan that
//  was given /Rotate 90, every line comes back as a tall, thin box. The
//  layout rules compare left edges, line heights and the header and
//  footer bands, so they misread such a page completely: measured on
//  review test pages, every line longer than a quarter of the page was
//  dropped as a "diagonal watermark", and some pages lost all their text
//  (2.1.1, which printed one line per Vision line, read them fine).
//
//  The fix: read the page's text direction from Vision's line outlines,
//  then turn the page's coordinates by a quarter or half turn so the
//  text reads left to right, top to bottom. Only geometry changes; the
//  text and Vision's reading order are untouched.
//

import Foundation
import CoreGraphics

nonisolated enum OCRPageOrientation {

    /// How a page must be turned so its text reads upright.
    enum Turn: Equatable {
        /// The text already reads upright.
        case upright
        /// Text reads bottom to top (baseline at +90°): turn the page
        /// clockwise.
        case clockwise
        /// Text reads top to bottom (baseline at -90°): turn the page
        /// counter-clockwise.
        case counterClockwise
        /// Text is upside down (baseline at 180°).
        case halfTurn
    }

    // MARK: - Thresholds

    /// A line runs in a direction when its baseline is within this many
    /// degrees of it: OCRBox.minimumRotationDegrees, the same line between
    /// "tilted" and "diagonal" (scan tilt measured up to 10°; every
    /// watermark at 44.7-45.3°, which counts for no direction).
    static var directionToleranceDegrees: CGFloat { OCRBox.minimumRotationDegrees }

    /// The page turns only when more than this share of its recognised
    /// characters runs in one non-upright direction. Measured on 6,460
    /// Vision lines (the failing document, the 13-document regression set
    /// forced through OCR, the harness fixtures): only 3 lines run
    /// sideways, all diagram or handwriting debris of 2-6 characters on
    /// otherwise upright pages, so no measured page turns. A page with a
    /// sideways table beside upright text stays as it is (its sideways
    /// lines are kept as content; see OCRBox.isRotatedDiagonally).
    static let minimumShare = 0.5

    // MARK: - Turning

    /// The page, turned upright if its text runs sideways or upside down;
    /// otherwise unchanged.
    static func upright(_ page: OCRLayoutPage) -> OCRLayoutPage {
        let rotation = turn(for: page)
        guard rotation != .upright else { return page }

        let blocks = page.blocks.map { block -> OCRBlock in
            switch block {
            case .lines(let lines):
                return .lines(lines.map { turned($0, by: rotation) })
            case .table(let markdown, let box, let lines):
                return .table(markdown: markdown, box: turned(box, by: rotation),
                              lines: lines.map { turned($0, by: rotation) })
            }
        }
        // A quarter turn swaps the page's width and height.
        let size = rotation == .halfTurn ? page.size : CGSize(width: page.size.height, height: page.size.width)
        return OCRLayoutPage(number: page.number, size: size, blocks: blocks,
                             figureBoxes: page.figureBoxes.map { turned($0, by: rotation) },
                             isHandwritten: page.isHandwritten)
    }

    /// Which way the page's text runs, by a character-weighted vote of
    /// the lines that have an outline (text-layer lines don't vote).
    static func turn(for page: OCRLayoutPage) -> Turn {
        var characters: [Turn: Int] = [:]
        var total = 0
        for block in page.blocks {
            let lines: [OCRLine]
            switch block {
            case .lines(let blockLines): lines = blockLines
            case .table(_, _, let tableLines): lines = tableLines
            }
            for line in lines {
                guard let outline = line.outline else { continue }
                let count = line.text.count
                total += count
                if let direction = direction(of: OCRBox.baselineAngle(of: outline, pageSize: page.size)) {
                    characters[direction, default: 0] += count
                }
            }
        }
        guard total > 0 else { return .upright }
        for candidate in [Turn.clockwise, .counterClockwise, .halfTurn]
        where Double(characters[candidate] ?? 0) > minimumShare * Double(total) {
            return candidate
        }
        return .upright
    }

    /// The turn that would make a baseline at `angle` degrees upright;
    /// nil when the line is diagonal (no direction).
    static func direction(of angle: CGFloat) -> Turn? {
        let quarter = (angle / 90).rounded()                 // nearest multiple of 90°
        guard abs(angle - quarter * 90) < directionToleranceDegrees else { return nil }
        switch Int(quarter) {
        case 0: return .upright
        case 1: return .clockwise
        case -1: return .counterClockwise
        default: return .halfTurn                         // ±180°
        }
    }

    // MARK: - Geometry

    /// One normalized point (bottom-left origin, as Vision reports it)
    /// after turning the page. Worked out in page points and divided by
    /// the turned page's size; for a clockwise turn, a point (X, Y) of a
    /// W x H page goes to (Y, W - X) on the H x W page, so normalized
    /// (x, y) goes to (y, 1 - x).
    static func turned(_ point: CGPoint, by turn: Turn) -> CGPoint {
        switch turn {
        case .upright: return point
        case .clockwise: return CGPoint(x: point.y, y: 1 - point.x)
        case .counterClockwise: return CGPoint(x: 1 - point.y, y: point.x)
        case .halfTurn: return CGPoint(x: 1 - point.x, y: 1 - point.y)
        }
    }

    /// A box after turning: the box around its turned corners (exact for
    /// quarter turns).
    static func turned(_ box: CGRect, by turn: Turn) -> CGRect {
        let corners = [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY)].map { turned($0, by: turn) }
        return CGRect(x: min(corners[0].x, corners[1].x), y: min(corners[0].y, corners[1].y),
                      width: abs(corners[0].x - corners[1].x), height: abs(corners[0].y - corners[1].y))
    }

    /// A line after turning. Its outline's corners keep their roles (the
    /// bottom edge is still the baseline), so the turned line reads at
    /// about 0°.
    static func turned(_ line: OCRLine, by turn: Turn) -> OCRLine {
        var result = line
        result.box = turned(line.box, by: turn)
        result.outline = line.outline.map { outline in
            OCRLineOutline(bottomLeft: turned(outline.bottomLeft, by: turn),
                           bottomRight: turned(outline.bottomRight, by: turn),
                           topLeft: turned(outline.topLeft, by: turn))
        }
        return result
    }
}
