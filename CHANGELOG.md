# Changelog

All notable changes to Distill.md are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/).

## [2.3.0] - 2026-12-19

OCR'd PDFs read closer to the page: line-end punctuation is checked
against the ink, figures stay out of the text, numbered documents get
their section headings, paragraphs survive page breaks, and covers
printed light on dark are read. Handwritten notes drawn as vector ink
are recognised as handwriting.

### Added
- **Text inside a figure comes out as a labelled quote block.** On OCR'd
  pages of tagged PDFs (which mark their figures, as Word's exports do),
  each figure is taken out of the text flow. Its caption becomes a line
  of its own, right after the text above it, and the labels OCR reads
  inside the figure follow in a quote block headed *Text in the figure
  (OCR):*, one row of the figure per line, with " · " between the labels
  on a row. Before, those labels came out scattered between paragraphs,
  a caption could land before its paragraph or inside a sentence, and a
  misread label could become a heading. On every OCR'd page, tagged or
  not, a "Figure N:" printed apart from its title is put back on it
  (unless it ends a sentence of the paragraph above), a caption set on
  two or more lines stays one caption in the layouts 2.2.0 joined (see
  Known limitations for the exceptions), and a line of prose that
  starts "Figure 3." stays in its paragraph. In the 66-page test
  document whose words are images, all 7 captions now follow the
  paragraph above them.
- **Handwritten notes drawn as vector ink are recognised.** Note-taking
  apps export handwriting as filled pen-stroke paths, with no text and
  no images. Distill now tells those pages from printed text converted
  to outlines by the shape of the strokes and how often a shape repeats
  (66 of 67 pages of three handwritten lecture PDFs; none of 281 pages
  of 16 other test PDFs, and none of 136 installed font families
  converted to outlines). On those pages, bullets drawn by hand, which
  OCR reads as a letter ("D", "1", "→"), become list items when another
  line of the page starts at the same left edge (21 lines on those 67
  pages, each a real bullet).

### Fixed
- **Commas read as full stops at the end of a line, and characters that
  aren't there.** Vision tends to read the end of a printed line as the
  end of a sentence. The final mark of each OCR'd line (. , : ;) is now
  checked against the page render, where a comma hangs below the
  baseline and a full stop sits on it, and a "|", "l" or "/" that Vision
  added after the last word is dropped when the page shows no such
  stroke (one character at most). A missing mark is never added, and a
  line is left as read when it ends in a capital "I" (a Roman numeral:
  "Annex III"), in letters that touch (bold, tightly tracked or
  typewriter faces), in type under about 10 pt, or in a full stop the
  render doesn't show (in small or light type a printed full stop can
  be too faint to see). Text printed light on dark is checked in the
  page's negative reading; handwriting is left as read. In the 66-page
  test document, a full stop followed by a lowercase word went from 26
  cases to 8, the 4 stray "|" are gone, and so are the 7 clause numbers
  that had gained a "/" or a second "1". On 220 synthetic pages in 29
  typefaces at 7-11 pt (3,740 lines), no line end changes.
- **Covers printed light on dark.** A page with a dark background is now
  also read in negative, and the two readings are merged, so a white
  title is neither lost nor doubled. A line only the negative reads is
  added only when OCR is reasonably confident of it, and a line both
  read takes the negative's words only when that reading covers at
  least 90% of the line. A page is also OCR'd when it paints at least 2
  line-long word pictures (before, it needed at least 5 word pictures),
  so a cover title drawn as a few pictures over a web address in real
  text is read too. The 66-page test document's cover title now comes
  through; 2.2.0 kept only its web address.
- **Section headings in numbered documents.** A numbered line whose next
  clause is its own first sub-clause ("4-2", then "4-2-1") now heads a
  section however its title is set: in bold at body size, numbered "1-"
  rather than "1.", starting with a digit, or longer than ten words. In
  the 66-page test document: 50 headings (was 34), all 50 among the
  hand-checked reference's 54, and all at the reference's level.
- **Paragraphs across page breaks.** A paragraph that goes on with a
  lowercase word on the next page is now joined to it even after a full
  stop (an OCR misread, or "e.g."), and so is its last line standing
  apart at the top of the next page, if that line ends a sentence. A
  short label or heading at the top of the page is not joined, nor is a
  running header (unless it starts in lowercase and ends in a full
  stop), nor a paragraph that opens with a name like "macOS" or
  "iPad". In a list, a line ending in "!", "?" or ";" ends its item, so a
  question's part "(d)" no longer joins the "(c)" above it. A word OCR
  cut in two on one row is whole again when the document uses the
  joined word elsewhere. In the 66-page test document, five of the six
  paragraphs 2.2.0 split at a page break are whole, and the 4 places
  where it joined two paragraphs into one are apart.
- **Watermark and page-number scraps.** A piece of a diagonal watermark
  that OCR reads on its own (sideways, or as other letters) is dropped
  when other pages show the whole watermark at that place and the piece
  lies along the watermark's line in letters nearly as tall as the
  watermark's. Sideways text beside the watermark, such as a title up
  the margin, stays, and so does sideways text across it in smaller
  letters. A page number printed in a circle is recognised when OCR
  reads it part circled, part plain.
- The dictionary that decides whether a hyphen at the end of an OCR'd
  line belongs to the word is now chosen by a vote across the
  document's lines. It was chosen from the opening words, so a cover
  with a few words in another language could pick the wrong dictionary
  for the whole document. Text PDFs are unaffected.

### Changed
- OCR'd pages take 2-5% longer (380 to 389 ms a page on the 66-page
  test document, 355 to 373 ms on a 22-page one; handwritten pages
  about 2% longer).

### Known limitations
- **Handwriting is read no better than before:** about 82% of the
  handwritten words (354 of 432 on 13 hand-transcribed lecture pages),
  and no maths: formulas come out garbled or not at all. Some
  hand-drawn bullets are still missed, and a line written under an item
  without a bullet can end up inside that item.
- **Figure text is only as good as OCR, and only tagged PDFs say where a
  figure is.** On an untagged scan, a figure's labels still come out as
  lines between the paragraphs (its caption is still repaired). On a
  tagged page, everything inside a box the PDF tags as a figure goes
  into the quote block: a framed sidebar tagged as a figure comes out
  one quote row per printed line, and a title printed over a tagged
  banner loses its heading.
- **Some caption layouts still come out split or out of order** (no
  words are lost):
  - a caption set close above a paragraph takes in that paragraph's
    lines when the caption has no final mark or its last line runs to
    the margin (as in 2.2.0), and a paragraph that goes on in lowercase
    under a centred or indented caption is taken in up to its first
    capitalised line; on a tagged page those lines come before the
    figure's labels;
  - a caption's next line that starts further left and doesn't start in
    lowercase (a source note longer than a centred title) becomes a
    paragraph of its own, and a hanging-indented caption's last words go
    into the quote block when another short label sits on their row;
  - a caption that runs over a page or column break ends at the break;
    its last words start a paragraph of their own, or join the paragraph
    above a tagged figure;
  - when OCR reads a caption line in two pieces, the caption ends at the
    first piece, and the rest becomes a paragraph of its own, prints
    after the caption, or (at the foot of a column) starts the next
    page's first paragraph;
  - a lowercase legend row right under a caption above the figure gives
    its first label to the caption, and on a two-column page a caption
    above a full-width figure can take the other column's line on its
    row into the quote block;
  - a figure comes after the last line above it, so one set beside a
    paragraph comes before that paragraph, two side by side can come
    right to left, and one at the top of a column other than the first
    comes first on its page, with any paragraph its caption took in, and
    can land inside a sentence carried over from the page before. On
    two-column pages with tagged figures this makes paragraphs slightly
    worse than 2.2.0 overall (262 against 265 of 452 whole on a
    synthetic test set); single-column and untagged pages come out
    better;
  - a caption with no figure on its page stays where OCR read it, which
    can be after the paragraph below it, and a paragraph that runs on
    past it is split there (as in 2.2.0).
- **A full stop read in the middle of a line stays** (mostly a comma
  misread): only line ends are checked against the ink. So does a full
  stop Vision adds at a line end mid-sentence, and any line end in type
  under about 10 pt. In some display and hairline faces a line-final
  mark can still be swapped, or a final "l" or "i" dropped: 39 of 72,128
  synthetic test lines in 46 faces at 6-14 pt, all in six such faces.
- A sideways word set across the line of a diagonal watermark, in
  letters at least 0.8 of the watermark's height, is taken for a piece
  of the watermark and dropped.
- **Page breaks:** a paragraph that opens with an all-lowercase name
  ("npm") right after a full line ending in a full stop is joined to the
  paragraph before it, and so is the next page's lowercase continuation
  to a footnote at the foot of the page. When only a paragraph's last
  few words go over a page or column break, they start a paragraph of
  their own if they start with a capital and have no final mark ("Monday
  to Friday"). A paragraph's last line standing apart at the top of the
  next page with no final mark also starts a paragraph of its own (once
  in the 66-page test document), since a running header looks the same.
- A label in the margin that OCR reads before the text above it can
  land one block early, before the heading it sits under.
- A word hyphenated at a line end is joined without its hyphen when the
  dictionary knows the closed form ("co-operate" as "cooperate"), unless
  the document uses the hyphenated form elsewhere.
- Contents pages still lose their page numbers, and tables OCR doesn't
  detect still come out one cell per line, as in 2.2.0.

## [2.2.0] - 2026-12-14

Scanned and image-only PDFs: words drawn as pictures are now OCR'd, and
OCR'd pages keep their paragraphs, headings, lists, and tables.

### Added
- **Tables on OCR'd PDF pages become Markdown tables.** The text of
  scanned and image-only pages is still read by the same recognizer as
  in 2.1.1; Vision's document recognition runs alongside it only to find
  tables. Before a table is emitted, strict checks reject anything that
  is really a form, side-by-side lists, a contents page, wrapped prose,
  or a table whose columns Vision merged, and its cells are checked
  against the recognizer's independent reading of the same lines, so a
  table missing more than 15% of their words is rejected. Rejected
  tables stay plain lines as before, except that a form is read across,
  each label followed by its value. Empty cells and
  short cells read in the wrong script (an acronym under a watermark)
  get a second, closer read. A table is placed where it sits on the
  page, even when Vision lists the text below it (its caption, the next
  section) first.
- **OCR'd pages keep their paragraphs, headings, and lists.** Vision
  returns one line per printed line, so OCR'd text used to break after
  every line, mid-sentence. A layout pass now rebuilds the structure
  from the line boxes, on OCR'd pages only:
  - wrapped lines are joined into paragraphs, and line-end hyphens are
    removed only when the joined word is a real word;
  - numbered section titles ("3-1 …", "IV. RESULTS") and title-size
    text become headings;
  - bullets become nested Markdown lists;
  - page numbers, running headers and footers, and diagonal watermarks
    are dropped, including the stray piece of a watermark that OCR
    sometimes reads on its own (a slanted "SPEC" of "SPECIMEN");
  - double-spaced documents, two-column pages, right-to-left text, and
    CJK text are handled;
  - scans whose text runs sideways or upside down (a landscape page
    scanned sideways, a page given the wrong rotation) are turned
    upright first, so their lines are laid out like any other page.
  Bullets and page numbers that Vision misses are taken from the page's
  own text layer. Text PDFs are unaffected.

### Fixed
- **PDFs whose words are drawn as pictures are now OCR'd.** Some
  producers (e.g. Word, when a font's licence forbids embedding) paint
  every word as a small stencil image. Those pages carry only page
  numbers and bullets as real text, which could be long enough to skip
  OCR, so the words were lost. Distill now counts such word images per
  page and OCRs the page when there are at least as many of them as real
  words, keeping the OCR text only if it reads more words than the text
  layer. Text PDFs are unaffected: apart from the U+FFFC fix below, every
  text PDF tested converts byte-identically to 2.1.1. (A text page is only reconsidered when it
  paints at least 5 word-sized stencil images and has no more real words
  than that, and its text is replaced only if OCR reads more words.)
- Stray object-replacement characters (U+FFFC) no longer appear in PDF
  output. PDFKit inserts one for every picture in a tagged PDF; they
  also let near-empty pages skip OCR.
- PDF image extraction skips page backgrounds and other decoration the
  PDF marks as an artifact (one document linked the same background 21
  times), skips invisible images, and keeps transparency: images with a
  soft mask are saved as PNGs with an alpha channel instead of on a
  solid black background. An image whose soft mask can't be applied
  exactly (a mask of a different size or bit depth, JPEG-encoded, or
  with /Decode) is now skipped; 2.1.1 saved it without transparency.
- Image extraction no longer crashes on a PDF whose image claims an
  impossibly large size (2.1.1 did). PDF pages are also scanned with
  hard limits now, so a malformed or hostile file (self-invoking forms,
  millions of nested states) can't crash or stall the conversion.

### Changed
- OCR renders pages at 216 dpi (was 180) in a colour-aware greyscale, so
  small type and light or coloured text read more reliably.
- The `distill` CLI, the MCP server, and the DistillCore engine now
  require macOS 26.5, like the app. In 2.1.1 the bundled CLI still ran
  on macOS 15 when launched directly, even though the app didn't; CLI or
  MCP users on macOS 15 to 26.4 should stay on 2.1.1.

### Known limitations
- **OCR can't produce `±`, `²` or `µ`.** They're outside Vision's
  character set, so "±5 MHz" comes out as "+5 MHz" (or "#5", "÷5") and
  "dBm/m²" as "dBm/m". Sometimes the sign becomes a digit instead
  ("±10 MHz" as "110 MHz"), which looks like a real value, so check
  OCR'd offsets and tolerances against the source. Distill doesn't
  guess them back: any rule that did would also rewrite genuine "+" and
  "#" text.
- **Tables Vision doesn't detect stay one cell per line.** Their cells
  come out column by column, a one-character cell can be lost, and the
  caption can land between columns, so read such a table against the
  source. (In the failing document, 2 of its 7 numbered tables.)
- **Other OCR misreads remain**, as Vision reads them: a digit 1 as the
  letter I in short codes ("PNC1" as "PNCI"), and a comma as a full stop.
  The new 216 dpi render reads scans better overall (word recall 0.827
  vs 0.821 per page across 55 test scans), but individual pages can
  still come out worse: the harness's tiny 4-line test scan now loses
  the first letter of two lines on every run ("First" as "irst").
- On a page turned upright, a page number printed in the page's
  original direction is kept as a line.
- **The first OCR after installing can take a minute or more** while
  macOS prepares Vision's models (55-61 s measured for a new binary);
  later conversions take about a third of a second per page.

## [2.1.1] - 2026-11-07

Polish release: the product is now named Distill.md, clean builds are
warning-free, and every version number comes from one place.

### Added
- `PrivacyInfo.xcprivacy`, declaring no data collection, no tracking,
  and the two required-reason APIs actually used — file timestamps
  (C617.1) and user defaults (CA92.1).

### Changed
- **Renamed to Distill.md.** Display name only: Finder's Open With, the
  Dock, the menu bar, the window title, and the About window now read
  "Distill.md". The bundle identifier, the `distill` command, and the
  `distill` MCP server key are unchanged, so existing settings, folder
  grants, and client configs keep working.
- **One version number for everything.** `Config/Version.xcconfig` now
  feeds the app, `distill --version`, and the MCP server's reported
  version. Previously the CLI hard-coded its own and could drift.
- Entitlements are explicit files rather than derived from build
  settings (the entitlements themselves are unchanged).

### Fixed
- Clean builds are warning-free. Concurrency annotations in the Finder
  Quick Action now match how it actually runs (off the main thread), and
  the MCP server no longer uses the SDK's deprecated `.text(_:)` factory.
  No behavior change in either.
- The app's `Info.plist` is no longer copied into the bundle's Resources.

## [2.1.0] - 2026-07-25

### Added
- **ZIP archive conversion** — drop a .zip and get one combined
  Markdown document: every supported file inside is converted under a
  `# path/inside/zip` section header in stable path order; skipped
  entries (unsupported formats, nested archives) are listed at the
  end. Junk (`__MACOSX/`, `.DS_Store`, hidden files) is ignored.
  Untrusted-input guards: 500 MB / 1,000-entry caps, path-traversal
  (zip-slip) rejection, no recursion into nested archives. Available
  in the app, the CLI, and MCP.
- **Session output override** — the status bar's destination readout
  is now a control: pick "Next to original files" or a one-off folder
  for *this session only*. The Settings default is untouched (and wins
  again on next launch); the status bar shows "— this session" while
  an override is active, and Settings notes when it's being
  overridden. Session folder grants are deliberately not persisted.

### Changed
- Drop-zone and About format lists now include the Office formats and
  ZIP.

## [2.0.1] - 2026-07-13

Performance release — supersedes 2.0.0.

Measured (Time Profiler, same batch → preview → clear workload):
main-thread CPU 34.8 s → 13.5 s; hangs 8 → 3 with cumulative hang time
22.3 s → 4.3 s; SwiftUI ViewGraph work 22.9 s → 3.6 s; AttributeGraph
invalidation 9.3 s → 0.1 s; NSView teardown 11.9 s → 1.6 s.

A residual 2.27 s Severe Hang traced to the raw preview laying out one
giant glyph layer (CA::Transaction::commit). The raw view now renders
in lazy ~1.5 KB line-boundary chunks, so only visible text lays out:
a third profiler run on a 300 KB raw preview shows **zero hangs** and
CA::Transaction::commit down from 9.1 s to 0.2 s. (Trade-off: drag
selection doesn't span chunk boundaries — Copy remains the
whole-document path.)

The preview now also *streams*: selecting a file cancels the previous
file's in-flight parse (stale batches can never reach the UI), the
first ~25 blocks render from a small first batch while the rest keeps
parsing in the background, and switching away clears the old tree in
one cheap transaction. Measured on a huge → small → huge selection
sequence (PreviewFirstPaint signposts, Instruments): first content in
**58 ms / 59 ms**, zero hangs.

### Fixed
- **Preview and Clear no longer hang.** Time Profiler showed ~96% of
  CPU time on the main thread with Severe Hangs when previewing a
  large converted file or clearing a big batch. The queue no longer
  keeps every document's Markdown in memory (the output file is the
  source of truth), the preview loads and parses on a background task,
  and large outputs display the first 50 KB with a "Show full output"
  control. Copy and auto-copy always deliver the complete document,
  read back from disk.
- CLI: when an unquoted path with spaces splits into several "no such
  file" errors, the error now includes the exact quoted path to use.
  (Quoted paths always worked.)

### Verified
- DOCX hyperlinks: display text is preserved (`[text](url)`); a
  `[url](url)` result means the document's visible text was the URL
  itself. Now regression-locked in the harness.
- The regression harness (fixtures + runner) now lives in the repo
  under `convtest/` with deterministic regeneration scripts.

## [2.0.0] - 2026-07-08

The integration release: Distill.md becomes usable by other tools, not
just humans.

### Added
- **MCP server** — `distill mcp` speaks the Model Context Protocol
  over stdio (official Swift SDK), so Claude Desktop and Claude Code
  can convert documents directly. Tools: `convert_to_markdown`,
  `convert_file`, `list_supported_formats`.
- **`distill` CLI** — shipped inside the app at
  `Contents/Helpers/distill`: `convert` (with `--output-dir`,
  `--front-matter`, `--extract-images`, `--stdout`), `list-formats`,
  and `install-cli` (symlinks itself into /usr/local/bin).
- **Image extraction** (off by default) — embedded images from Word,
  PowerPoint, and PDF land in `<name>-assets/` next to the .md, linked
  at their positions, deduplicated by content hash.
- **Clipboard conversion** — ⌘⇧V converts HTML/RTF on the clipboard to
  Markdown in place; plain text passes through with a note.
- **Multi-column PDFs** — unambiguous two-column pages now read left
  column then right, with conservative guard rails (anything uncertain
  keeps the old order).

### Changed
- The conversion engine now lives in **DistillCore**, a standalone
  local Swift package shared by the app, the CLI/MCP helper, and the
  test harness.
- The helper binary is intentionally unsandboxed (headless tools can't
  request file grants); the app remains fully sandboxed.

## [1.1.0] - 2026-07-08

Fidelity release: existing converters get measurably better output.

### Added
- **PPTX tables** — slide tables now convert to Markdown tables in their
  slide position. Merged cells keep the value in the origin cell and
  leave continuation cells empty.
- **DOCX hyperlinks** — link URLs are resolved from the document's
  relationships and emitted as `[text](url)`; internal anchor links
  keep their text.
- **XLSX dates** — date/time-formatted cells render as ISO 8601
  (`2026-07-08`, `14:30`, or both) instead of raw serial numbers.
  Handles built-in and custom number formats, both the 1900 date system
  (including Excel's leap-year quirk) and the 1904 system.
- **YAML front matter** (optional, off by default) — a Settings toggle
  prepends source, date, format, page/slide/sheet count, and the token
  estimate to converted files. Markdown inputs with existing front
  matter are left untouched.

### Changed
- **Token estimates** are now content-aware: code and URLs count at
  ~3 characters per token, CJK text at ~1.3, prose at ~4 — instead of a
  flat chars÷4. Still an estimate, still zero dependencies.
- Quick Action: no more "Couldn't communicate with a helper
  application" dialog; the app comes forward on its own when files
  arrive.

## [1.0.0] - 2026-07-08

First release.

### Added

**Conversion**
- Converters for PDF, DOCX, PPTX, XLSX, legacy .doc/.rtf, HTML, CSV/TSV,
  and TXT/Markdown — all fully native (Apple frameworks + ZIPFoundation
  and CoreXLSX).
- On-device OCR fallback (Vision framework) for PDF pages without a text
  layer; per page, so mixed documents keep their real text.
- DOCX: headings by style, bold/italic, bullet vs numbered lists resolved
  through numbering.xml, tables.
- PPTX: one section per slide with title, body bullets, and speaker notes.
- XLSX: one Markdown table per sheet; shared/inline strings, formula
  results, sparse-cell padding.
- Legacy .doc/.rtf via macOS's built-in textutil, piped through the same
  HTML-to-Markdown parser used for .html input.
- Duplicate-safe output naming (name.md, name-2.md, …) — never overwrites.

**App**
- Drag-and-drop queue with per-file status, type icons, and failure reasons.
- Markdown preview pane with Rendered/Raw toggle, Copy and Open buttons.
- Token count estimate (chars ÷ 4) per converted file.
- Output modes: alongside the source file, or a single chosen folder —
  sandbox-correct via security-scoped bookmarks with a one-time
  Grant Access prompt per folder.
- Optional auto-copy to clipboard after single-file conversions.
- Light and dark mode.

**System integration**
- Finder Quick Action: right-click files → "Convert to md".
- "Open With → Distill.md" for all supported formats.
- Watch folder: files added to a chosen folder convert automatically
  while Distill.md runs (Markdown files skipped to prevent loops).
- File menu with Add Files… (⌘O) and Convert All (⌘⏎); custom About window.
