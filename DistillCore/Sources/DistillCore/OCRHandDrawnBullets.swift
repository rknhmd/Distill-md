//
//  OCRHandDrawnBullets.swift
//  DistillCore
//
//  Part of step 1 of the OCR layout pass, for handwritten pages only
//  (PDFInkCensus): bullets drawn by hand are read as letters.
//
//  Vision has no symbol for a hand-drawn "▷" or arrow, so it reads one
//  as the nearest character: "D Seed trays", "1 Soil mix",
//  "I Pruning", "1) Bean poles", "→ compost bins". The item then
//  starts with a stray letter, and the layout pass sees no list.
//
//  The text alone can't tell "D Seed trays" from a sentence, but the
//  page's geometry can: bullets of one list start at the same left edge.
//  So a line that starts with one of those look-alike tokens becomes a
//  bullet item ("•", which the rest of the pass already handles) when
//  another line of the page starts at the same left edge (within the
//  alignment tolerance) with a look-alike token or a real "•" bullet.
//
//  Measured on three handwritten lecture PDFs (67 pages): the rule
//  turned 21 lines into items, all of them hand-drawn bullets on the
//  page image. On 13 hand-transcribed pages, 13 of 20 "▷" items now come
//  out as clean list items (1 before). The other 7 are out of its reach:
//  Vision dropped 6 markers altogether (the line starts with the item's
//  first word) and garbled one formula. It never runs on printed pages;
//  run there as an experiment, it would have changed no line of a
//  66-page OCR'd consultation document (one look-alike, no aligned peer).
//
//  Guards against ordinary text:
//    • "I" counts only before a capitalised word: "I went" is English,
//      "I Pruning" is a bullet;
//    • a group of nothing but "1" and "1)" stays as written: two items
//      numbered 1 at one edge are more likely two short numbered lists,
//      or quantities ("1 Egg" / "1 Onion"), than bullets;
//    • the next word must start with a letter or "(" — "1 = 2" is math.
//

import Foundation
import CoreGraphics

nonisolated enum OCRHandDrawnBullets {

    /// A line starting with a hand-drawn bullet as Vision reads it.
    /// Group 1 is the look-alike token, group 2 the first letter of the
    /// item's text.
    static let lookAlike = try! NSRegularExpression(
        pattern: #"^(D|I|l|\||1|1\)|[1DIl|]>|>|→|»|▷|⊳|▹|Þ)\s+([A-Za-z(])"#)

    /// Tokens that are also ordinary numbering: a group made only of
    /// these is left alone.
    static let numberLike: Set<String> = ["1", "1)"]

    /// Rewrites the look-alike token of each qualifying line to "•".
    /// Lines are judged on the unmodified slots; nil slots are skipped.
    static func recover(_ slots: inout [OCRBox?], bodyHeight: CGFloat) {
        let tolerance = OCRLayout.alignTolerance * bodyHeight

        // Each candidate's token, and every line that may vouch for one.
        var tokens: [Int: String] = [:]
        var bulleted: [Int] = []
        for (index, line) in slots.enumerated() {
            guard let line else { continue }
            if let token = lookAlikeToken(line.text) {
                tokens[index] = token
            } else if case .bullet(strong: true, _) = OCRBlockClassifier.marker(line.text) {
                bulleted.append(index)
            }
        }

        var rewrites: [Int: String] = [:]
        for (index, token) in tokens {
            guard let line = slots[index] else { continue }
            let peers = (Array(tokens.keys) + bulleted).filter { peer in
                guard peer != index, let other = slots[peer], other.region == line.region else { return false }
                return abs(other.x0 - line.x0) <= tolerance
            }
            guard !peers.isEmpty else { continue }
            // A group of nothing but "1"/"1)" (this line and its peers)
            // reads as numbering, not bullets.
            let group = [token] + peers.map { tokens[$0] ?? "•" }
            guard !group.allSatisfy(numberLike.contains) else { continue }
            let body = line.text.dropFirst(token.count).drop(while: \.isWhitespace)
            rewrites[index] = "• " + body
        }
        for (index, text) in rewrites { slots[index]?.text = text }
    }

    /// The look-alike token the line starts with, if it qualifies.
    static func lookAlikeToken(_ text: String) -> String? {
        guard let match = lookAlike.prefixMatch(in: text),
              let tokenRange = Range(match.range(at: 1), in: text),
              let nextRange = Range(match.range(at: 2), in: text) else { return nil }
        let token = String(text[tokenRange])
        // "I" is a word: a bullet only before a capitalised word.
        if token == "I", !(text[nextRange].first?.isUppercase ?? false) { return nil }
        return token
    }
}
