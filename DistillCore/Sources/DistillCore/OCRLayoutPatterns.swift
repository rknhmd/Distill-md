//
//  OCRLayoutPatterns.swift
//  DistillCore
//
//  Every regular expression the OCR layout pass uses, in one place.
//
//  These are NSRegularExpression, not Swift Regex literals. Measured on
//  the 22-page failing document: Swift Regex made the layout pass take
//  428 ms; NSRegularExpression is about 250x faster per match (0.0005 ms
//  against 0.12 ms), so the whole pass takes a few milliseconds.
//

import Foundation

nonisolated enum OCRLayoutPatterns {

    // MARK: Page furniture

    /// A printed page number: "12", "(12)", "- 12 -", "Page 12",
    /// "Page 12 of 40", "12 / 40". Group 1 is the number.
    static let pageNumber = compile(#"(?i)^(?:page\s+)?[\(\[\-–—\s]*(\d{1,4})[\)\]\-–—\s]*(?:(?:of|/)\s*\d{1,4})?$"#)

    /// Digit runs, replaced by "#" so "Page 3 of 9" and "Page 4 of 9"
    /// share one running-footer key.
    static let digits = compile(#"\d+"#)

    // MARK: Hyphenation

    /// A line ending in a word broken with a hyphen: letters, then "-",
    /// at the end of the line, and not the tail of a longer compound
    /// ("High-Usage-" or "4100-" don't match). Group 1 is the letters.
    static let hyphenatedEnding = compile(#"(?:^|[^\w\-])([A-Za-z]+)-$"#)

    /// The lowercase letters a continuation line starts with ("lations"
    /// in "lations and..."). Used with prefixMatch.
    static let lowercaseRun = compile(#"[a-z]+"#)

    // MARK: Labels and list markers

    /// A lone label that Vision often reports as its own line, left of
    /// the text it belongs to: "2-1", "13-", "4.", "a)", "(iv)", or a
    /// bullet glyph ("•", "-", "o", ...). "(3)" is deliberately not a
    /// label: it is how equations are numbered, and absorbing it would
    /// pull an equation number into the text beside it.
    static let lonelyLabel = compile(#"^(?:\d{1,3}(?:[.\-]\d{1,3})*[.)\-]?|\(?[A-Za-z][.)]|\([ivxIVX]{1,4}\)|[•●○◦▪■□▫‣⁃∙➢►▶✓✔❖◆◇\-–*o])$"#)

    /// A bullet glyph that is never anything else, followed by text.
    /// Used with prefixMatch; the match ends where the item's text starts.
    static let strongBullet = compile(#"[•●○◦▪■□▫‣⁃∙➢►▶✓✔❖◆◇]\s*(?=\S)"#)

    /// A character that is a bullet only in context: "-", "–" or "*"
    /// followed by a space and a non-digit (so the minus in "- 2 dBm" is
    /// not a bullet), or a letter "o" (Wingdings' bullet, as Vision reads
    /// it) followed by an uppercase letter.
    static let weakBullet = compile(#"(?:[\-–*]|o(?=\s+[A-Z]))\s+(?=[^\d\s])"#)

    /// A numbered or lettered item: "1.", "2)", "1-", "(a)", "b.", "iv)".
    /// The next character must start text, so "2-1 Active" (a clause
    /// number) and "3.5 GHz" (a decimal) are not items.
    static let numberedItem = compile(#"(?:\(?\d{1,3}[.)\-]|\(?[a-z][.)]|\([ivx]{1,4}\)|[ivx]{1,4}[.)])\s*(?=[^\d\s.\-)])"#)

    /// The start of a numbered clause that numberedItem leaves out: a
    /// multi-level number ("4-12 Term", "4-2-7-1 The", "4.2.1 Fees"; a
    /// dotted one needs three levels, so "3.5 GHz" is not one) or a
    /// capital letter ("C. Ferry", "(B) Route"; the space after it keeps
    /// "U.S." out). Used with prefixMatch, by the join ladder only.
    static let clauseStart = compile(#"(?:\d{1,3}(?:-\d{1,3})+|\d{1,3}(?:\.\d{1,3}){2,}|\(?[A-Z][.)])\s+(?=\S)"#)

    // MARK: Headings

    /// A section number and the title after it: "8. Storage", "8-2
    /// Storage", "8.2.1) Storage", "2- Terms", "5- 60 GHz band".
    /// Group 1 is the number ("8-2"), group 2 the trailing ".", ")" or
    /// "-" if any. The title starts with a capital or a digit; a digit, or
    /// a "-" after the number, only counts where the document's outline
    /// backs the number (OCRBlockClassifier.numberedHeadingLevel).
    static let sectionNumber = compile(#"(\d{1,2}(?:[.\-]\d{1,2}){0,4})([.)\-])?\s+(?=[A-Z0-9])"#)

    /// A clause number at the start of a line, as the document outline
    /// reads it (OCRDocumentOutline): "4-2-7" or "8.2", alone or before
    /// text, or "2-" or "3." before text. Group 1 is the number, group 2
    /// a trailing "." or "-". Text after it must start with a letter, a
    /// digit or "(", so "57.5 - 66.5 GHz" is no clause number, and
    /// neither is "2400 MHz" (it has no separator).
    static let clauseNumber = compile(#"^(\d{1,3}(?:[.\-]\d{1,3})*)([.\-])?(?:\s+(?=[A-Za-z0-9(])|$)"#)

    /// A Roman-numeral section: "IV. Results".
    static let romanSection = compile(#"[IVX]{1,5}\.\s+(?=[A-Z])"#)

    /// The first line of a two-line numbered heading starts with a digit
    /// or a Roman numeral.
    static let headingStart = compile(#"\d|[IVX]{1,5}\."#)

    /// Two ASCII letters in a row: a heading needs at least one word.
    static let twoLetters = compile(#"[A-Za-z]{2}"#)

    /// Captions and notes look like short numbered headings ("Table 3
    /// Results") but aren't. Used with prefixMatch.
    static let caption = compile(#"(?i)(?:figure|fig\.|table|chart|exhibit|source|note)\b"#)

    // MARK: Figures

    /// A figure caption: "Figure 3:", "Figure 3.", "Fig. 3 -", "Figure
    /// 2-1:", followed by its title or nothing. Not "Figure 4 shows" or
    /// "Figure 4, which" (a sentence that starts with a reference to a
    /// figure), nor "Figure 5 - the wind rose - shows" (a dash, then a
    /// lowercase word: the sentence goes on). Used with prefixMatch.
    static let figureCaption = compile(
        #"(?:Figure|FIGURE|Fig\.|FIG\.)\s*\d{1,3}(?:[.\-]\d{1,3})?\s*(?:[:.](?:\s|$)|[\-–—](?:\s+(?![\s\p{Ll}])|$))"#)

    /// A caption's label alone on a line: "Figure 1:", "Fig. 2.", "Fig. 3 -".
    static let figureCaptionLabel = compile(#"^(?:Figure|FIGURE|Fig\.|FIG\.)\s*\d{1,3}(?:[.\-]\d{1,3})?\s*[:.\-–—]?$"#)

    /// "... in 2 steps. Figure 2:": a caption label printed at the end of
    /// the line above its title, after a finished sentence. Group 1 is
    /// the sentence, group 2 the label.
    static let trailingFigureCaptionLabel = compile(#"^(.*[.!?;])\s+((?:Figure|FIGURE|Fig\.|FIG\.)\s*\d{1,3}(?:[.\-]\d{1,3})?\s*:)$"#)

    // MARK: Rendering

    /// Text at the start of a line that Markdown would read as syntax:
    /// a list marker ("- ", "+ ", or one alone), a heading ("# ", or "#"
    /// alone), a quote (">"), a whole line of "-", "=", "*" or "_" (a
    /// heading underline or a horizontal rule), or an HTML tag ("<div").
    /// Such lines are escaped with a backslash.
    static let markdownSyntax = compile(#"[\-+*](?:\s|$)|#{1,6}(?:\s|$)|>|(?:[\-=*_]\s*)+$|<[A-Za-z/!?]"#)

    /// The patterns are literals, so a failure to compile is a
    /// programming error caught the first time the harness runs.
    private static func compile(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }
}

extension NSRegularExpression {

    /// The first match anywhere in `text`. For patterns written as
    /// ^…$ this is a whole-string match.
    nonisolated func firstMatch(in text: String) -> NSTextCheckingResult? {
        firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }

    /// A match that starts at the beginning of `text`.
    nonisolated func prefixMatch(in text: String) -> NSTextCheckingResult? {
        firstMatch(in: text, options: .anchored, range: NSRange(text.startIndex..., in: text))
    }

    /// Whether the pattern matches anywhere in `text`.
    nonisolated func matches(_ text: String) -> Bool {
        firstMatch(in: text) != nil
    }
}
