// Regression harness: runs DistillCore's public engine API against the
// fixture files — the same entry point the app, CLI, and MCP server use.
// Usage: swift run convtest <samples-dir>

import Foundation
import CoreGraphics
import ImageIO
import PDFKit
import DistillCore

let samplesDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "samples", isDirectory: true)
var failures: [String] = []

@MainActor
func run(_ name: String, expectFailure: Bool = false) async {
    let url = samplesDir.appendingPathComponent(name)
    print("\n===== \(name) =====")
    guard let type = FileType.detect(from: url) else {
        print("!! no FileType detected")
        failures.append("\(name): type detection failed")
        return
    }
    do {
        let markdown = try await ConversionEngine.convert(fileAt: url, type: type).markdown
        print(markdown, terminator: "")
        print("----- (\(markdown.count) chars, OK)")
        if expectFailure { failures.append("\(name): succeeded but should have failed") }
    } catch {
        print("!! \(expectFailure ? "expected failure" : "FAILED"): \(error.localizedDescription)")
        if !expectFailure { failures.append("\(name): \(error.localizedDescription)") }
    }
}

// Phase 1 formats
await run("sample.txt")
await run("Ch25 textbook.txt")   // spaces in filenames (v2.0.1 item 2)
await run("sample.csv")
await run("sample.tsv")
await run("sample.html")
await run("sample.pdf")

// Office formats
await run("feature.docx")
await run("sample.docx")
await run("deck.pptx")
await run("real.pptx")
await run("budget.xlsx")
await run("budget1904.xlsx")
await run("sample.rtf")
await run("sample.doc")

// OCR
await run("scanned.pdf")

// Archives
await run("mixed.zip")
await run("zipslip.zip", expectFailure: true)
await run("toomany.zip", expectFailure: true)

// Error paths
let emptyURL = samplesDir.appendingPathComponent("empty.txt")
FileManager.default.createFile(atPath: emptyURL.path, contents: Data())
await run("empty.txt", expectFailure: true)
try? Data("not a pdf".utf8).write(to: samplesDir.appendingPathComponent("fake.pdf"))
await run("fake.pdf", expectFailure: true)
try? Data("not a zip".utf8).write(to: samplesDir.appendingPathComponent("fake.docx"))
await run("fake.docx", expectFailure: true)

// ===== v1.1 unit checks: front matter + token estimator =====
print("\n===== front matter =====")
let fm = FrontMatter.header(
    sourceName: "Report: final.pptx",
    format: .pptx,
    result: ConversionResult(markdown: "x", unitCount: 24, unitLabel: "slides"),
    tokenEstimate: 3200
)
print(fm, terminator: "")
if !fm.hasPrefix("---\n") || !fm.contains("slides: 24") || !fm.contains("tokens: ~3200")
    || !fm.contains("\"Report: final.pptx\"") || !fm.hasSuffix("---\n\n") {
    failures.append("front matter malformed")
}
if !FrontMatter.contentAlreadyHasFrontMatter("---\ntitle: x\n---\nbody", type: .markdown) {
    failures.append("front-matter double-emit guard broken")
}
if FrontMatter.contentAlreadyHasFrontMatter("--- not front matter", type: .plainText) {
    failures.append("front-matter guard triggers on non-markdown")
}

print("\n===== token estimator =====")
let prose = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 50)
let cjk = String(repeating: "这是一个用于测试的句子，日本語の文もあります。", count: 100)
let code = "```swift\n" + String(repeating: "let value = compute(alpha: a, beta: b) + helper(x)\n", count: 40) + "```"
let proseTokens = TokenEstimator.estimate(prose)
let cjkTokens = TokenEstimator.estimate(cjk)
let codeTokens = TokenEstimator.estimate(code)
let proseRatio = Double(prose.count) / Double(proseTokens)
let cjkRatio = Double(cjk.count) / Double(cjkTokens)
let codeRatio = Double(code.count) / Double(codeTokens)
print(String(format: "prose: %.2f chars/tok, cjk: %.2f, code: %.2f", proseRatio, cjkRatio, codeRatio))
if !(cjkRatio < 2.0) { failures.append("CJK should tokenize near 1.3 chars/token") }
if !(codeRatio < 3.5) { failures.append("code should tokenize near 3 chars/token") }
if !(proseRatio > 3.5 && proseRatio < 4.6) { failures.append("prose should stay near 4 chars/token") }

// ===== v2 checks: image extraction =====
print("\n===== image extraction =====")
/// Converts with image extraction on and checks the asset and link
/// counts. Returns the result so a caller can inspect the assets.
@MainActor @discardableResult
func runImageCheck(_ name: String, expectAssets: Int, expectLinks: Int) async -> ConversionResult? {
    let url = samplesDir.appendingPathComponent(name)
    guard let type = FileType.detect(from: url) else {
        failures.append("\(name): type detection failed"); return nil
    }
    do {
        let result = try await ConversionEngine.convert(
            fileAt: url, type: type, options: ConversionOptions(extractImages: true)
        )
        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("distill-img-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }

        let mdURL = outDir.appendingPathComponent("out.md")
        let final = try AssetWriter.materialize(
            markdown: result.markdown, assets: result.assets, besideMarkdownAt: mdURL
        )
        let linkCount = final.components(separatedBy: "out-assets/").count - 1
        let assetFiles = (try? FileManager.default.contentsOfDirectory(
            atPath: outDir.appendingPathComponent("out-assets").path)) ?? []

        print("\(name): assets=\(result.assets.count) files=\(assetFiles.count) links=\(linkCount) \(assetFiles.sorted())")
        if final.contains("distill-asset://") { failures.append("\(name): placeholder not rewritten") }
        if result.assets.count != expectAssets { failures.append("\(name): expected \(expectAssets) assets, got \(result.assets.count)") }
        if assetFiles.count != expectAssets { failures.append("\(name): expected \(expectAssets) asset files, got \(assetFiles.count)") }
        if linkCount != expectLinks { failures.append("\(name): expected \(expectLinks) links, got \(linkCount)") }
        return result
    } catch {
        failures.append("\(name) (images): \(error.localizedDescription)")
        return nil
    }
}
// DOCX embeds the identical PNG twice: 1 deduped asset, 2 links.
await runImageCheck("feature.docx", expectAssets: 1, expectLinks: 2)
// pptxgenjs deck: one PNG on slide 2.
await runImageCheck("real.pptx", expectAssets: 1, expectLinks: 1)
// cupsfilter JPEG PDF: one DCT image.
await runImageCheck("photo.pdf", expectAssets: 1, expectLinks: 1)
// Extraction OFF must leave no placeholders and no assets.
do {
    let url = samplesDir.appendingPathComponent("feature.docx")
    let plain = try await ConversionEngine.convert(fileAt: url, type: .docx)
    if plain.markdown.contains("distill-asset://") || !plain.assets.isEmpty {
        failures.append("extraction off but placeholders/assets present")
    }
}

// ===== v2 checks: snippet conversion (clipboard backend) =====
print("\n===== snippet conversion =====")
let snippetHTML = "<h2>Title</h2><p>Some <b>bold</b> text and a <a href=\"https://x.dev\">link</a>.</p>"
let snippetMD = ConversionEngine.markdown(fromHTML: snippetHTML)
print(snippetMD, terminator: "")
if !snippetMD.contains("## Title") || !snippetMD.contains("**bold**") || !snippetMD.contains("[link](https://x.dev)") {
    failures.append("markdown(fromHTML:) output wrong")
}
do {
    let rtfData = try Data(contentsOf: samplesDir.appendingPathComponent("sample.rtf"))
    let rtfMD = try ConversionEngine.markdown(fromRTF: rtfData)
    if !rtfMD.contains("**Annual Report**") || !rtfMD.contains("| Q1 | 10 |") {
        failures.append("markdown(fromRTF:) output wrong")
    }
    print("rtf snippet: \(rtfMD.count) chars OK")
} catch {
    failures.append("markdown(fromRTF:) threw: \(error.localizedDescription)")
}

// ===== v2 checks: multi-column PDF reading order =====
print("\n===== pdf columns =====")
do {
    let two = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("twocol.pdf"), type: .pdf
    ).markdown
    func pos(_ needle: String, in text: String) -> Int {
        text.range(of: needle).map { text.distance(from: text.startIndex, to: $0.lowerBound) } ?? -1
    }
    let l8 = pos("LEFT-8", in: two), r1 = pos("RIGHT-1", in: two)
    let title = pos("TWO COLUMN TEST", in: two)
    print("twocol: title@\(title) LEFT-8@\(l8) RIGHT-1@\(r1)")
    if title != 0 { failures.append("twocol: title should lead the page") }
    if l8 < 0 || r1 < 0 || l8 > r1 { failures.append("twocol: left column must complete before right begins") }

    let one = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("onecol.pdf"), type: .pdf
    ).markdown
    var lastIndex = -1
    for n in 1...8 {
        let p = pos("SINGLE-\(n)", in: one)
        if p < lastIndex { failures.append("onecol: SINGLE-\(n) out of order — reordering touched a single-column page") }
        lastIndex = p
    }
    print("onecol: sequence preserved")
} catch {
    failures.append("pdf columns: \(error.localizedDescription)")
}


// ===== v2.0.1 item 3: DOCX hyperlink display text is preserved =====
print("\n===== docx hyperlink text =====")
do {
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("feature.docx"), type: .docx
    ).markdown
    if md.contains("[**the docs**](https://example.com/docs%28v2%29)") {
        print("anchor text preserved: [**the docs**](…)")
    } else {
        failures.append("docx hyperlink display text dropped or malformed")
    }
    if !md.contains("internal section.") || md.contains("[internal section]") {
        failures.append("docx internal anchor should stay plain text")
    }
} catch {
    failures.append("docx hyperlink check: \(error.localizedDescription)")
}

// ===== v2.2: PDFs whose words are drawn as images =====
// Fixtures from tools/gen-pdf-image-fixtures.swift.
print("\n===== pdf words drawn as images =====")
do {
    // Five pages whose words are stencil images (three encodings, a
    // /Figure page, a rotated page with an offset media box); the text
    // layer holds only a footer and bullets. Vision output varies run to run (measured), so check
    // robust phrases, never exact text.
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("wordimages.pdf"), type: .pdf
    ).markdown
    print(md, terminator: "")
    let lower = md.lowercased()
    func hits(_ phrases: [String], maxPerPhrase: Int) -> Int {
        phrases.map { min(maxPerPhrase, lower.components(separatedBy: $0).count - 1) }.reduce(0, +)
    }
    // Pages 1-4 repeat these: 16 possible hits, 2.1.1 found 0. A page
    // that isn't OCR'd loses 4; the margin of 2 absorbs OCR noise.
    let upright = hits(["north library", "seed packets", "greenhouse", "new members"], maxPerPhrase: 4)
    // Page 5 (rotated) has its own lines, placed where a renderer that
    // forgets to swap width and height for /Rotate 90 can't see them.
    let rotated = hits(["autumn fair", "first monday", "notice board"], maxPerPhrase: 1)
    print("phrase hits: upright \(upright)/16, rotated page \(rotated)/3")
    if upright < 14 { failures.append("wordimages: only \(upright)/16 phrase hits — image-drawn words not OCR'd") }
    if rotated < 2 { failures.append("wordimages: rotated page unread (\(rotated)/3) — check the render canvas") }
    if md.unicodeScalars.contains("\u{FFFC}") { failures.append("wordimages: U+FFFC leaked into output") }
    if md.components(separatedBy: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces) == "•" }) {
        failures.append("wordimages: bullet-only line (text layer kept instead of OCR)")
    }
    // Page 4's /Figure picture has no caption and no text in it: it must
    // leave no block behind, which would split the list around it.
    if matches(md, "(?m)^ *- .*\\n\\n *- ") {
        failures.append("wordimages: a blank line splits a list (an empty figure block?)")
    }
} catch {
    failures.append("wordimages: \(error.localizedDescription)")
}
do {
    // Real text must stay byte-exact: six stencil icons above a paragraph
    // (more words than stencils → no OCR), and a /Figure picture whose
    // U+FFFC placeholder must vanish.
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("textlayer-guards.pdf"), type: .pdf
    ).markdown
    let expected = """
        Recycling guide for the shared kitchen
        Rinse jars and tins before they go in the blue crate.
        Paper and card belong in the green crate by the door.
        Food scraps go in the small caddy under the sink.
        Batteries are collected at the front desk on Fridays.

        Floor plan of the community hall
        The main room seats forty people at round tables.
        A small kitchen opens onto the garden at the back.
        Storage for chairs and trestles is beside the stage.

        """
    if md == expected {
        print("textlayer-guards: text layer kept byte-exact, no U+FFFC")
    } else {
        print(md, terminator: "")
        failures.append("textlayer-guards: text-layer output changed (OCR'd, or U+FFFC kept)")
    }
} catch {
    failures.append("textlayer-guards: \(error.localizedDescription)")
}

// Image extraction guards: of 7 images, only 3 are real pictures (see
// the generator). 2.1.1 gave 6 assets and 7 links.
await runImageCheck("pdfimages.pdf", expectAssets: 3, expectLinks: 3)
do {
    // The soft-masked "Logo" must keep its transparency and its true
    // colour (200, 100, 40) where it is half transparent — the PDF stores
    // that colour pre-blended with black (/Matte), so this checks the
    // un-blending too.
    let result = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("pdfimages.pdf"), type: .pdf,
        options: ConversionOptions(extractImages: true)
    )
    /// RGBA of the pixel at (x, y), un-premultiplied.
    func pixel(_ data: Data, x: Int, y: Int) -> [Int]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: image.width * 4, space: sRGB,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let raw = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = raw.assumingMemoryBound(to: UInt8.self) + (y * image.width + x) * 4
        let alpha = Int(bytes[3])
        guard alpha > 0 else { return [0, 0, 0, 0] }
        return (0..<3).map { Int(bytes[$0]) * 255 / alpha } + [alpha]
    }
    let halfTransparent = result.assets.compactMap { pixel($0.data, x: 12, y: 8) }.filter { abs($0[3] - 128) <= 2 }
    if let logo = halfTransparent.first,
       abs(logo[0] - 200) <= 3, abs(logo[1] - 100) <= 3, abs(logo[2] - 40) <= 3 {
        print("pdfimages: soft mask applied as alpha, matte removed: \(logo)")
    } else {
        failures.append("pdfimages: soft-masked image lost its alpha or colour (\(halfTransparent))")
    }
} catch {
    failures.append("pdfimages alpha: \(error.localizedDescription)")
}

// Tables on OCR'd pages. p1 is a ruled table whose words are images;
// p2 is a "Label: value" form that Vision also reports as a table and
// the form-label guard must veto. Exactly one Markdown table must come
// out. Structure and a few cells are checked, never exact OCR
// text (measured stable at 8 render settings from 2.5 to 3.5 px/pt).
do {
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("ocrtables.pdf"), type: .pdf
    ).markdown
    print(md, terminator: "")
    let lines = md.components(separatedBy: "\n")
    let separators = lines.indices.filter { lines[$0].hasPrefix("|---|") }
    /// "| a | b |" → ["a", "b"]
    func cells(_ line: String) -> [String] {
        String(line.dropFirst(2).dropLast(2)).components(separatedBy: " | ")
    }
    if separators.count != 1 {
        failures.append("ocrtables: expected exactly 1 Markdown table, found \(separators.count) (a guard let the form through?)")
    } else {
        let separator = separators[0]
        let header = cells(lines[separator - 1])
        let body = lines[(separator + 1)...].prefix { $0.hasPrefix("|") }.map(cells)
        let lower = { (s: String) in s.lowercased() }
        let hasClassD = body.contains {
            $0.count == 3 && lower($0[0]).contains("class d") && $0[1] == "40" && lower($0[2]).contains("event coverage")
        }
        // The caption stays a plain line, outside the table, and comes
        // after it, as on the page. Vision lists it before the table's
        // cells at 216 dpi grey (after them at 180 dpi RGB);
        // OCRTableSegmenter moves the table up past text that lies
        // below it, so either order comes out right. Blank lines around
        // the table let Markdown see it as a table.
        let lastRow = separator + body.count
        let captionPlain = lines.indices.contains {
            $0 > lastRow && lines[$0].lowercased().hasPrefix("table 3")
        }
        let blankAround = separator >= 2 && lines[separator - 2].isEmpty
            && lines.indices.contains(lastRow + 1) && lines[lastRow + 1].isEmpty
        if header.count != 3 || body.count != 4 {
            failures.append("ocrtables: table is \(body.count + 1)x\(header.count), expected 5x3")
        } else if !lower(header.joined(separator: " ")).contains("device class") || !hasClassD {
            failures.append("ocrtables: table cells wrong (header \(header), 'Class D | 40 | …' row \(hasClassD))")
        } else if !captionPlain || !blankAround {
            failures.append("ocrtables: caption not a plain line after the table (\(captionPlain)) or no blank lines around the table (\(blankAround))")
        } else {
            print("ocrtables: one 5x3 table, caption a plain line after it, form kept as lines")
        }
    }
    if !md.lowercased().contains("portable spectrum") {
        failures.append("ocrtables: form page's words missing")
    }
} catch {
    failures.append("ocrtables: \(error.localizedDescription)")
}

// ===== v2.2: paragraph structure on OCR'd pages (OCRLayout) =====
// ocrlayout.pdf: 3 scanned pages (tools/gen-pdf-image-fixtures.swift).
// 2.1.1 passed 1 of these 10 checks. Phrases are short and avoid single
// long words, so a stray OCR misread can't fail them.
print("\n===== ocr layout =====")
do {
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("ocrlayout.pdf"), type: .pdf
    ).markdown
    print(md, terminator: "")
    let lines = md.components(separatedBy: "\n")
    let checks: [(String, Bool)] = [
        ("numbered heading '## 1. Introduction'", lines.contains("## 1. Introduction")),
        ("sub-heading '### 3-1 Late Returns and Fines'", lines.contains("### 3-1 Late Returns and Fines")),
        // Both phrases cross a line break on the page.
        ("wrapped paragraph joined into one line", lines.contains {
            $0.contains("in the old hall. It sets out the conditions") && $0.contains("use of the shared stock")
        }),
        ("hanging label '2-1' merged into its definition", lines.contains { $0.hasPrefix("2-1 Lending Period") }),
        ("3-level list nesting", md.contains("- Option 1:\n  - Membership is open")
            && lines.contains { $0.hasPrefix("    - Residents of") }),
        ("hanging-indent question joined", lines.contains {
            $0.hasPrefix("1- Do you think") && $0.contains("set for powered garden")
        }),
        ("page numbers dropped", !lines.contains { ["1", "2", "3"].contains($0.trimmingCharacters(in: .whitespaces)) }),
        ("running footer dropped", !md.contains("Draft for internal discussion")),
        ("diagonal watermark dropped", !md.uppercased().contains("INTERNAL DISC")),
        // "short-" ends a line and "shortloan" is no word: the hyphen stays.
        ("compound hyphen kept", md.contains("short-loan")),
    ]
    let failed = checks.filter { !$0.1 }.map(\.0)
    print("ocrlayout: \(checks.count - failed.count)/\(checks.count) structure checks")
    if !failed.isEmpty { failures.append("ocrlayout: \(failed.joined(separator: "; "))") }
} catch {
    failures.append("ocrlayout: \(error.localizedDescription)")
}
do {
    // Double-spaced: wrapped lines sit about 2.2 body lines apart, past
    // the default paragraph threshold (1.95), so only the pitch learned
    // from the document keeps the (doubled) introduction one paragraph.
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("ocrlayout-double.pdf"), type: .pdf
    ).markdown
    let introLines = md.components(separatedBy: "\n").filter { $0.contains("This policy describes") }
    if introLines.count == 1, introLines[0].components(separatedBy: "This policy describes").count == 3 {
        print("ocrlayout-double: double-spaced introduction kept as one paragraph")
    } else {
        print(md, terminator: "")
        failures.append("ocrlayout-double: double-spaced paragraph split into \(introLines.count) parts")
    }
} catch {
    failures.append("ocrlayout-double: \(error.localizedDescription)")
}
// ocroutline.pdf: numbered sections only the clause outline confirms
// (OCRDocumentOutline), and a question part after a "?" line
// (tools/gen-pdf-image-fixtures.swift). 2.2.0 passed 1 of these 6 checks.
do {
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("ocroutline.pdf"), type: .pdf
    ).markdown
    let lines = md.components(separatedBy: "\n")
    let checks: [(String, Bool)] = [
        ("'1-' section as the sibling of a confirmed one", lines.contains("## 1- Overview")),
        ("'2-' section confirmed by its '2-1'", lines.contains("## 2- Borrowing Rules")),
        ("13-word section title confirmed by its '2-2-1'", lines.contains { $0.hasPrefix("### 2-2 Opening Hours") }),
        ("title starting with a digit confirmed by its '3-1'", lines.contains { $0.hasPrefix("## 3- 24 Hour") }),
        ("clause '2-1' stays a paragraph", lines.contains { $0.hasPrefix("2-1 Each member") }),
        ("part (b) not joined onto part (a)'s '?' line",
         lines.contains { $0.hasPrefix("(a) Should the") && !$0.contains("(b)") }
            && lines.contains { $0.hasPrefix("(b) Would you") }),
    ]
    let failed = checks.filter { !$0.1 }.map(\.0)
    print("ocroutline: \(checks.count - failed.count)/\(checks.count) outline checks")
    if !failed.isEmpty {
        print(md, terminator: "")
        failures.append("ocroutline: \(failed.joined(separator: "; "))")
    }
} catch {
    failures.append("ocroutline: \(error.localizedDescription)")
}
do {
    // ocrtables.pdf's form page: Vision reads each label and its value
    // as two lines on one row. The pair must stay together (label line,
    // then value line); edge-based rules alone put the paragraph break
    // between them, gluing each value to the next label.
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("ocrtables.pdf"), type: .pdf
    ).markdown
    let lines = md.components(separatedBy: "\n")
    let pairs = [("Applicant name", "Jordan"), ("Department", "Civil"), ("Supervisor", "Placeholder")]
    let kept = pairs.filter { label, value in
        guard let index = lines.firstIndex(where: { $0.hasPrefix(label) }) else { return false }
        return lines.indices.contains(index + 1) && lines[index + 1].contains(value)
    }
    if kept.count == pairs.count {
        print("ocrtables form: label/value pairs kept together")
    } else {
        failures.append("ocrtables form: only \(kept.count)/\(pairs.count) label/value pairs on consecutive lines")
    }
} catch {
    failures.append("ocrtables form: \(error.localizedDescription)")
}
for name in ["scanned.pdf", "photo.pdf"] {
    // The source text has three blank lines before "After three blanks";
    // the layout pass turns that gap into a paragraph break (2.1.1 lost
    // it). "econd" because Vision's first letter varies with the render.
    // The words must stay too. Phrases avoid the line starts: at the
    // shipped render Vision reads scanned.pdf's "First line with
    // trailing spaces" / "second line" as "irst line with trailing
    // space" / "econd lin" (measured: same in every run; 2.1.1's render
    // kept them), a known render trade-off, so only a worse loss fails.
    do {
        let md = try await ConversionEngine.convert(fileAt: samplesDir.appendingPathComponent(name), type: .pdf).markdown
        let missing = ["line with trailing", "After three blanks", "Done"].filter { !md.contains($0) }
        if !missing.isEmpty { failures.append("\(name): words lost: \(missing)") }
        let lines = md.components(separatedBy: "\n")
        if let index = lines.firstIndex(where: { $0.contains("After three blanks") }), index >= 2,
           lines[index - 1].isEmpty, lines[index - 2].contains("econd") {
            print("\(name): blank-line gap kept before 'After three blanks'")
        } else {
            failures.append("\(name): expected a paragraph break before 'After three blanks'")
        }
    } catch {
        failures.append("\(name) layout: \(error.localizedDescription)")
    }
}

// ocrsideways.pdf (tools/gen-pdf-image-fixtures.swift): p1 is a landscape
// scan stored sideways (text reads bottom to top), p2 an upright scan
// with /Rotate 90 (text reads top to bottom). Before OCRPageOrientation,
// the layout pass dropped every long sideways line as a "watermark" and
// kept only each page's title and last line. Each paragraph must survive
// and be joined into one line, which needs the page turned upright.
print("\n===== sideways scans =====")
do {
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("ocrsideways.pdf"), type: .pdf
    ).markdown
    print(md, terminator: "")
    let lines = md.components(separatedBy: "\n")
    // Phrases avoid "eastern" and "worn": at the shipped render Vision
    // reads the sideways page's "n" before a space unreliably.
    let pages: [(phrases: [String], first: String, last: String)] = [
        (["pier at low tide", "mooring ring", "old crane", "ferry slip", "harbour office"], "low tide", "harbour office"),
        (["apple trees", "southern fence", "four metres", "brambles", "dry summer"], "apple trees", "dry summer"),
    ]
    for (index, page) in pages.enumerated() {
        let hits = page.phrases.filter { md.contains($0) }.count
        let joined = lines.contains { $0.contains(page.first) && $0.contains(page.last) }
        print("ocrsideways p\(index + 1): \(hits)/\(page.phrases.count) phrases, paragraph joined: \(joined)")
        if hits < page.phrases.count - 1 {
            failures.append("ocrsideways p\(index + 1): only \(hits)/\(page.phrases.count) phrases (sideways text lost?)")
        }
        if !joined { failures.append("ocrsideways p\(index + 1): paragraph not joined (page not turned upright?)") }
    }
} catch {
    failures.append("ocrsideways: \(error.localizedDescription)")
}

// pdfhostile.pdf: a text page that also paints a 2^32 x 2^32 image, a
// 2x2 image with a 2^32 x 2^32 soft mask, and a self-invoking form. The
// census runs on every text page, so before the fix this crashed the
// conversion (Swift traps on integer overflow). The text must come out,
// with and without image extraction, and no image is extracted.
print("\n===== hostile objects =====")
do {
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("pdfhostile.pdf"), type: .pdf
    ).markdown
    if md.contains("hostile objects next to its text") && md.contains("never crash") {
        print("pdfhostile: converted, text kept")
    } else {
        failures.append("pdfhostile: text missing")
    }
} catch {
    failures.append("pdfhostile: \(error.localizedDescription)")
}
await runImageCheck("pdfhostile.pdf", expectAssets: 0, expectLinks: 0)

// ===== v2.2 end to end: a document whose words are all pictures =====
// textasimage.pdf and textlayer-edge.pdf, from tools/gen-textasimage.swift,
// with darkcover.pdf (a dark cover), ocrlineends.pdf (line-final
// punctuation), ocrpagebreak.pdf (paragraphs across page breaks) and
// ocrrepairs.pdf (cases the layout pass once got wrong).
print("\n===== words drawn as images, end to end =====")

/// Phrases from each page of textasimage.pdf, lowercased. A page counts
/// as read with all but one of its phrases: one OCR slip on a page
/// mustn't fail the run, a page that wasn't OCR'd loses them all.
let textAsImagePhrases = [
    ["cycle hire scheme", "docking stations", "weekly market", "repair shops", "concession fares"],
    ["parking income", "yearly fee", "ten year licence", "ride income", "same fares"],
    ["your response", "twenty docking", "return a cycle", "single ride", "town hall"],
    ["eight and sixteen", "payment terminal", "step-free access", "scheme app", "typical docking station"],
    ["four classes", "second year", "after the review", "market square", "seafront promenade"],
]
/// A line that is only part of the diagonal "SPECIMEN" watermark
/// (Vision often reads a fragment: "SPEC", "SP"). textasimage.pdf and
/// ocrrepairs.pdf both carry it.
let isWatermarkPiece = { (line: String) in
    let text = line.trimmingCharacters(in: .whitespaces)
    return text.count >= 2 && "SPECIMEN".contains(text)
}
/// Page 5's table (the generator's stationClassRows), header first.
let stationClassTable = [
    ["Station class", "Docks", "Typical location"],
    ["Class A", "10", "Residential street"],
    ["Class B", "12", "Market square"],
    ["Class C", "16", "Railway forecourt"],
    ["Class D", "20", "Seafront promenade"],
]

do {
    // The fixture must keep reproducing 2.1.1's failure: every page's
    // text layer passes the 10-character check yet holds only bullets
    // and "Page N of 5" (page 2: only bullets). Checked with PDFKit
    // directly, so a generator change can't quietly make the test easy.
    let url = samplesDir.appendingPathComponent("textasimage.pdf")
    if let document = PDFDocument(url: url) {
        for index in 0..<document.pageCount {
            let lines = (document.page(at: index)?.string ?? "")
                .replacingOccurrences(of: "\u{FFFC}", with: "")
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let isBullet = { (line: String) in ["•", "o", "-"].contains(line) }
            let onlyFurniture = lines.allSatisfy { isBullet($0) || matches($0, "^Page \\d+ of \\d+$") }
            let onlyBullets = lines.allSatisfy(isBullet)
            if lines.joined(separator: "\n").count < 10 || !onlyFurniture || (index == 1 && !onlyBullets) {
                failures.append("textasimage: page \(index + 1)'s text layer no longer mimics the bug (\(lines))")
            }
        }
    } else {
        failures.append("textasimage: PDFKit can't open the fixture")
    }

    let md = try await ConversionEngine.convert(fileAt: url, type: .pdf).markdown
    print(md, terminator: "")
    let lines = md.components(separatedBy: "\n")
    let lower = md.lowercased()
    var checks: [(String, Bool)] = textAsImagePhrases.enumerated().map { index, phrases in
        let hits = phrases.filter { lower.contains($0) }.count
        let label = index == 1 ? "page 2 (text layer only bullets) OCR'd" : "page \(index + 1) OCR'd"
        return ("\(label): \(hits)/\(phrases.count) phrases", hits >= phrases.count - 1)
    }
    /// A line that is only a page number: "3" or "Page 3 of 5". Limited
    /// to 1-5 so the table's dock counts (10-20) can never match, should
    /// the table ever come out as plain lines.
    let isPageNumber = { (line: String) in
        let text = line.trimmingCharacters(in: .whitespaces)
        return matches(text, "^Page \\d+ of \\d+$") || (Int(text).map { (1...5).contains($0) } ?? false)
    }
    checks += [
        ("a numbered heading ('## ' or '### ')", lines.contains { $0.hasPrefix("## ") || $0.hasPrefix("### ") }),
        ("a '- ' list with a nested item", lines.contains { $0.hasPrefix("- ") } && lines.contains { matches($0, "^ {2,}- ") }),
        ("no U+FFFC", !md.unicodeScalars.contains("\u{FFFC}")),
        ("no bullet-only line", !lines.contains { ["•", "o", "-"].contains($0.trimmingCharacters(in: .whitespaces)) }),
        ("no page-number line", !lines.contains(where: isPageNumber)),
        ("running footer dropped", !lower.contains("consultation draft")),
        ("diagonal watermark dropped", !md.contains("SPECIMEN") && !lines.contains(where: isWatermarkPiece)),
        // Page 4: the /Figure picture's caption is a paragraph of its own
        // (OCRFigureLayout), never joined to the text around it.
        ("figure caption on a line of its own", lines.contains { matches($0, "^Figure 1: .*docking station$") }),
    ]

    // The table: exactly one, 3 columns, and at least 80% of its 15
    // cells matching (one misread letter in a cell still counts).
    let tables = MarkdownTable.all(in: md)
    let rows = tables.first?.allRows ?? []
    let matched = stationClassTable.enumerated().flatMap { r, expectedRow in
        expectedRow.enumerated().map { c, expected in
            rows.indices.contains(r) && rows[r].indices.contains(c) && textSimilarity(rows[r][c], expected) >= 0.8
        }
    }.filter { $0 }.count
    let cellCount = stationClassTable.count * 3
    checks.append(("one 3-column table, \(matched)/\(cellCount) cells (found \(tables.count) tables)",
                   tables.count == 1 && tables[0].header.count == 3 && matched * 10 >= cellCount * 8))

    let failed = checks.filter { !$0.1 }.map(\.0)
    for (name, passed) in checks { print("  \(passed ? "ok  " : "FAIL") \(name)") }
    print("textasimage: \(checks.count - failed.count)/\(checks.count) checks")
    if !failed.isEmpty { failures.append("textasimage: \(failed.joined(separator: "; "))") }
} catch {
    failures.append("textasimage: \(error.localizedDescription)")
}

// Image extraction on the same document: the word pictures (stencils,
// Word's 2x2 pattern images) and the watermark are not pictures. Only
// the /Figure-tagged 60x40 photo may come out.
if let result = await runImageCheck("textasimage.pdf", expectAssets: 1, expectLinks: 1) {
    let sizes = result.assets.compactMap { asset -> String? in
        guard let source = CGImageSourceCreateWithData(asset.data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return "\(image.width)x\(image.height)"
    }
    if sizes != ["60x40"] { failures.append("textasimage: extracted \(sizes), expected only the 60x40 figure") }
}

do {
    // Real text that must keep its text layer byte for byte: none of
    // these pages paints its words as pictures, however few words or
    // however many images it has. (The /Figure page's U+FFFC goes, and
    // the blank line it leaves is kept, as on any other page.)
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("textlayer-edge.pdf"), type: .pdf
    ).markdown
    let expected = """
        Thank you all

        0.00 13.01 26.02 39.03 52.04
        7.31 20.32 33.33 46.34 59.35
        14.62 27.63 40.64 53.65 66.66
        21.93 34.94 47.95 60.96 73.97
        28.24 41.25 54.26 67.27 80.28
        35.55 48.56 61.57 74.58 87.59
        42.86 55.87 68.88 81.89 94.90
        49.17 62.18 75.19 88.20 4.21
        56.48 69.49 82.50 95.51 11.52
        63.79 76.80 89.81 5.82 18.83

        Field Trip Highlights 2026

        Our toolbox at a glance

        Twelve volunteers planted two hundred bulbs along the river path.
        The children's group painted new signs for the herb beds.

        Next month we will repair the fence beside the pond.
        Please bring gloves, a trowel and a bottle of water.

        """
    if md == expected {
        print("textlayer-edge: 5 text-layer pages kept byte-exact, no U+FFFC")
    } else {
        print(md, terminator: "")
        failures.append("textlayer-edge: text-layer output changed (a page was OCR'd, or U+FFFC kept)")
    }
} catch {
    failures.append("textlayer-edge: \(error.localizedDescription)")
}

do {
    // A white-on-navy cover whose title is only 4 word pictures (2 of
    // them line-long) over a real-text web address: the page must be
    // OCR'd although it paints fewer than 5 pictures (2.2.0 printed only
    // the address), and, being dark, it is read twice (OCRDarkPage), so
    // each title line must come out exactly once, not doubled.
    let url = samplesDir.appendingPathComponent("darkcover.pdf")
    let layer = PDFDocument(url: url)?.page(at: 0)?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
    if layer != "www.example.org" {
        failures.append("darkcover: the text layer no longer mimics the bug (\(layer ?? "nil"))")
    }
    let md = try await ConversionEngine.convert(fileAt: url, type: .pdf).markdown
    print(md, terminator: "")
    let lower = md.lowercased()
    let counts = ["harbour district", "consultation paper", "www.example.org"].map { phrase in
        (phrase, lower.components(separatedBy: phrase).count - 1)
    }
    print("darkcover: " + counts.map { "'\($0.0)' x\($0.1)" }.joined(separator: ", "))
    let wrong = counts.filter { $0.1 != 1 }
    if !wrong.isEmpty {
        failures.append("darkcover: " + wrong.map { "'\($0.0)' appears \($0.1)x, expected once" }.joined(separator: "; "))
    }
} catch {
    failures.append("darkcover: \(error.localizedDescription)")
}

do {
    // ocrlineends.pdf: every line of a words-as-images paragraph ends in
    // the punctuation the page prints (, ; : . each before a lowercase
    // and before a capital line). OCRLineEnds re-reads line ends from the
    // ink; a right mark must survive it. 2.2.0 already read all 8 right,
    // so this guards against the correction, not for it. One miss is
    // tolerated (a Vision misread elsewhere on the line).
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("ocrlineends.pdf"), type: .pdf
    ).markdown
    print(md, terminator: "")
    // The last word of each line with its mark, and the first word of
    // the next line: joined into one paragraph, they read "mark, space".
    let ends = ["morning, and", "Lane, Castle", "night; on", "Point; Sunday",
                "kinds: Single", "too. Two", "season: bicycles", "e.g. a pram"]
    let lost = ends.filter { !md.contains($0) }
    print("ocrlineends: \(ends.count - lost.count)/\(ends.count) line-final marks kept" + (lost.isEmpty ? "" : ", lost: \(lost)"))
    if lost.count > 1 { failures.append("ocrlineends: line-final marks changed or lost: \(lost)") }
} catch {
    failures.append("ocrlineends: \(error.localizedDescription)")
}

do {
    // ocrpagebreak.pdf: paragraphs that run on across page breaks (Rule 0
    // of the join ladder). p1 ends in "e.g." and p2 goes on in lowercase;
    // p2 ends mid-sentence and p3 finishes it in one line that stands
    // clear of the paragraph below, in the header band. 2.2.0 split both.
    // The "Note:" in p2's margin must stay out of the sentences.
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("ocrpagebreak.pdf"), type: .pdf
    ).markdown
    print(md, terminator: "")
    let lines = md.components(separatedBy: "\n")
    let joins = [("home address, e.g.", "a utility bill or a reader card"),
                 ("next reader in the queue after", "fifteen minutes, and the change")]
    for (end, start) in joins where !lines.contains(where: { $0.contains(end) && $0.contains(start) }) {
        failures.append("ocrpagebreak: '\(end)' and '\(start)' are not one paragraph across the page break")
    }
    let notes = lines.filter { $0.contains("Note:") }
    if notes.count != 1 || notes.contains(where: { $0.contains("utility bill") || $0.contains("fifteen minutes") }) {
        failures.append("ocrpagebreak: the margin label 'Note:' is lost, doubled or inside a carried-over sentence")
    }
    print("ocrpagebreak: page-break joins checked; 'Note:' on \(notes.count) line(s)")
} catch {
    failures.append("ocrpagebreak: \(error.localizedDescription)")
}

do {
    // ocrrepairs.pdf: cases an earlier build of the layout pass got
    // wrong (see makeRepairsPDF in tools/gen-textasimage.swift).
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("ocrrepairs.pdf"), type: .pdf
    ).markdown
    print(md, terminator: "")
    let lines = md.components(separatedBy: "\n")

    // p1: seven lines end in a Roman numeral, which the line-end check
    // must leave alone (12 pt, so it reads their ink). Each line read
    // must still have the numeral after the word before it, as long as
    // printed: Vision may read an "I" as "l", "1" or "|" (and a last one
    // as "T"), so a numeral is any of those characters, and a cut one is
    // shorter than printed or gone. Lines not read don't count, and one
    // numeral may be misread. Some builds' Vision drops lines (see the
    // note on Vision's state in PDFOCR.swift): three read is the floor,
    // reported apart from cut numerals.
    let numeralPage = md.range(of: "Harbour works").flatMap { start in
        md.range(of: "Tides", range: start.upperBound..<md.endIndex).map { String(md[start.upperBound..<$0.lowerBound]) }
    } ?? ""
    let numeralWords = numeralPage.split(whereSeparator: \.isWhitespace).map(String.init)
    let numeralLengths = ["phase": 2, "part": 3, "annex": 3, "henry": 4, "grade": 2, "class": 2, "book": 2]
    var headsRead = 0, numeralsCut: [String] = []
    for (index, word) in numeralWords.enumerated() {
        guard let length = numeralLengths[word.lowercased()] else { continue }
        headsRead += 1
        let next = index + 1 < numeralWords.count ? numeralWords[index + 1] : ""
        if next.wholeMatch(of: /[IVXlL1|]{0,3}[IVXlL1|T]/) == nil || next.count < length {
            numeralsCut.append("\(word) \(next)")
        }
    }
    if headsRead < 3 {
        failures.append("ocrrepairs: Vision read only \(headsRead) of p1's 7 numeral lines (rebuild and rerun; see PDFOCR.swift)")
    }
    if numeralsCut.count > 1 {
        failures.append("ocrrepairs: p1's line-final Roman numerals are cut (\(headsRead) lines read): \(numeralsCut)")
    }

    // p2-p3: the watermark (read on both pages) goes; the sideways title
    // beside it on p3 stays.
    if !lines.contains(where: { $0.contains("BERTHS") }) {
        failures.append("ocrrepairs: the sideways title 'BERTHS' beside the watermark is lost")
    }
    if lines.contains(where: { $0.contains("SPECIM") || isWatermarkPiece($0) }) {
        failures.append("ocrrepairs: the diagonal 'SPECIMEN' watermark is in the text")
    }

    // p4: the prose under the uncaptioned figure is one paragraph, its
    // line starting "Figure 3." included, and stays out of any figure
    // quote; the centred two-line caption is one caption.
    let prose = lines.filter { $0.localizedCaseInsensitiveContains("shown in") }
    if prose.count != 1 || prose.contains(where: { !$0.localizedCaseInsensitiveContains("inner channel") || $0.hasPrefix(">") }) {
        failures.append("ocrrepairs: the paragraph that wraps onto a line starting 'Figure 3.' is split or moved into a figure")
    }
    if !lines.contains(where: { $0.contains("Ferry routes across the bay") && $0.contains("winter route") }) {
        failures.append("ocrrepairs: the two-line centred caption 'Figure 2: ...' is not one caption")
    }
    print("ocrrepairs: \(headsRead - numeralsCut.count) of \(headsRead) line-final numerals kept; watermark, sideways title, figure prose and caption checked")
} catch {
    failures.append("ocrrepairs: \(error.localizedDescription)")
}

// ===== handwriting drawn as vector ink =====
// handwriting.pdf (tools/gen-handwriting.swift): p1-p2 are ink pages
// (glyph outlines of a handwriting font, jittered, one path per contour);
// p3 is printed text converted to outlines and p4 p1's font without the
// jitter, both of which must not count as ink. p1's ▷ bullets are drawn
// as one pen stroke each, which Vision reads as "D", as it reads the
// real notes' ▷: OCRHandDrawnBullets must make them list items. With
// images on, no page gets a page image: the PDF holds no pictures.
print("\n===== handwriting (vector ink) =====")
do {
    let url = samplesDir.appendingPathComponent("handwriting.pdf")
    let md = try await ConversionEngine.convert(fileAt: url, type: .pdf).markdown
    print(md, terminator: "")
    let lines = md.components(separatedBy: "\n")
    let items = ["Seed trays", "Bean poles", "Compost heap", "Pruning"]
    // p1's items as nested list items, once each. p4 (not ink) keeps its
    // "D" lines: a second set of items means the census took p4 for ink.
    // (p3 holds no bullet look-alikes, so its census result doesn't show
    // in the text.)
    let itemLines = lines.filter { line in line.hasPrefix("  - ") && items.contains { line.contains($0) } }
    let listed = items.filter { item in itemLines.contains { $0.contains(item) } }.count
    let phrases = ["Garden Planning", "Soil and Weather", "water the new rows", "library opens"]
    let found = phrases.filter { md.contains($0) }.count
    print("handwriting: \(listed)/\(items.count) hand-drawn bullets listed, \(found)/\(phrases.count) phrases")
    if listed < items.count - 1 { failures.append("handwriting: only \(listed)/\(items.count) hand-drawn bullets became list items") }
    if itemLines.count > items.count {
        failures.append("handwriting: \(itemLines.count) item lines; p4's printed 'D' lines became list items (the census took p4 for ink)")
    }
    if found < phrases.count - 1 { failures.append("handwriting: only \(found)/\(phrases.count) phrases read") }
} catch {
    failures.append("handwriting: \(error.localizedDescription)")
}
_ = await runImageCheck("handwriting.pdf", expectAssets: 0, expectLinks: 0)

// ===== zip combined-document assertions =====
print("\n===== zip structure =====")
do {
    let md = try await ConversionEngine.convert(
        fileAt: samplesDir.appendingPathComponent("mixed.zip"), type: .zip
    ).markdown
    func pos(_ n: String) -> Int {
        md.range(of: n).map { md.distance(from: md.startIndex, to: $0.lowerBound) } ?? -1
    }
    let sections = ["# data/budget.csv", "# docs/note.txt", "# docs/report.html"]
    var last = -1
    for s in sections {
        let p = pos(s)
        if p < 0 { failures.append("mixed.zip: missing section \(s)") }
        if p < last { failures.append("mixed.zip: sections out of path order at \(s)") }
        last = p
    }
    if !md.contains("## Skipped") { failures.append("mixed.zip: no Skipped list") }
    if !md.contains("image.png (unsupported format)") { failures.append("mixed.zip: unsupported entry not listed") }
    if !md.contains("nested.zip (nested archive") { failures.append("mixed.zip: nested archive not noted") }
    if md.contains("DS_Store") || md.contains("__MACOSX") || md.contains(".hidden") {
        failures.append("mixed.zip: junk/hidden entries leaked into output")
    }
    if !md.contains("Zipped Report") || !md.contains("| pen | 2 |") {
        failures.append("mixed.zip: member content missing")
    }
    print("sections in order, skipped list present, junk excluded")
} catch {
    failures.append("mixed.zip structure: \(error.localizedDescription)")
}

// ===== optional LOCAL acceptance check (see AcceptanceChecklist.swift) =====
// Runs only when DISTILL_ACCEPTANCE_PDF names a PDF on this machine.
if let path = ProcessInfo.processInfo.environment["DISTILL_ACCEPTANCE_PDF"], !path.isEmpty {
    let url = URL(fileURLWithPath: path)
    print("\n===== acceptance checklist: \(url.lastPathComponent) =====")
    do {
        let result = try await ConversionEngine.convert(fileAt: url, type: .pdf)
        // The document is third-party: its text is saved only where you
        // ask (DISTILL_ACCEPTANCE_OUT=/path/out.md), never to a temp folder.
        if let out = ProcessInfo.processInfo.environment["DISTILL_ACCEPTANCE_OUT"], !out.isEmpty {
            let saved = URL(fileURLWithPath: out)
            try? result.markdown.write(to: saved, atomically: true, encoding: .utf8)
            print("(output saved to \(saved.path))")
        }
        for item in AcceptanceChecklist.evaluate(markdown: result.markdown, pageCount: result.unitCount ?? 0) {
            print("[\(item.status.rawValue)] \(item.name): \(item.detail)")
            if item.status == .fail { failures.append("acceptance: \(item.name) — \(item.detail)") }
        }
    } catch {
        failures.append("acceptance: \(error.localizedDescription)")
    }
}

print("\n=========================")

print(failures.isEmpty ? "ALL CONVERSIONS PASSED" : "FAILURES:\n" + failures.joined(separator: "\n"))
exit(failures.isEmpty ? 0 : 1)

