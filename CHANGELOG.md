# Changelog

All notable changes to Distill.md are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/).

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
