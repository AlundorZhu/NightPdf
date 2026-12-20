# NightPdf

A PDF reader for iPhone, iPad, and Mac, made for reading in the dark.

- **Dark pages that keep their colors.** Pages invert their luminance but keep
  hues, so text turns light on a soft dark gray while a red line in a chart
  stays red; photos and other images keep their own colors.
- **Knock to scroll** (iPhone and iPad). Lay the device on a table and knock
  beside it: twice to scroll forward, three times to scroll back.
- **Search, contents, and page thumbnails**, with a Back button after following
  a link.
- **Vertical or horizontal scrolling**, and it remembers where you left off.

No accounts, no tracking, no network access. See the
[privacy policy](https://alundorzhu.github.io/NightPdf/privacy).

## Building

Open `NightPdf.xcodeproj` in Xcode 26 or later and run the `NightPdf` scheme.
One target builds for iOS, iPadOS, and macOS.

PDFs are read and drawn by [hayro](https://github.com/LaurenzV/hayro), in the
Rust crate `Sources/NightPdfCore/nightpdf-core`. Building needs [rustup](https://rustup.rs);
`cd Sources/NightPdfCore && rustup toolchain install` installs the compiler version and Apple
targets that `rust-toolchain.toml` there pins. The `NightPdfCore` target's "Build
Rust core" phase (`scripts/build-rust.sh`) builds the crate with cargo and
generates its Swift bindings with
[UniFFI](https://github.com/mozilla/uniffi-rs); the bindings are written at
build time, never checked in. The first build takes a few minutes longer while
cargo builds hayro and the bindings generator.

## Layout

| Folder | What's in it |
|---|---|
| `Sources/NightPdf/Core` | The document: Swift types over the Rust core (pages, text, links, layout) |
| `Sources/NightPdf/Viewer` | The document view: tiled page layers, zoom and scrolling, selection, accessibility |
| `Sources/NightPdf/Reader` | The reader around it: bars and menus, search, contents, knock to scroll, settings |
| `Sources/NightPdf/App`, `Sources/NightPdf/Support` | The app's entry point, file watching, logging, memory pressure |
| `Sources/NightPdfCore/nightpdf-core` | Rendering, night colors, page geometry, page text, text selection, search, links, outline and annotations, and the worker pool, exposed to Swift through UniFFI |
| `Sources/NightPdfCore/vendor` | hayro and hayro-interpret 0.10.0 with this app's changes |
| `Tests` | Unit tests, the test plan, and test PDFs (`Tests/Assets`) |
| `scripts` | The Rust build phase, the Mac memory test runner, acknowledgements |
| `ci_scripts` | Xcode Cloud's post-clone script; Xcode Cloud only looks for it beside the project |
| `AppStore`, `docs` | The store listing, and the site with the privacy policy |

`vendor/hayro` and `vendor/hayro-interpret` in `Sources/NightPdfCore` are the
published 0.10.0 sources with a patch each, and `Cargo.toml` there points the
two crates at them.
The patches add glyph emboldening, byte counting in the glyph cache, where
images were drawn (night mode leaves them in their own colors), and the bits per component of raster images.
`vendor/hayro.patch` and `vendor/hayro-interpret.patch` hold exactly
what differs from the published crates: to move to a newer hayro, apply them to
its sources.

## Tests

- Test PDFs are not in git: `scripts/fetch-test-pdfs.sh` downloads them from mozilla/pdf.js's
  `test/pdfs` at the commit it pins (Apache License 2.0). `Tests/Assets/SHA256SUMS` lists them,
  and the script checks each against it on every run.
- Unit tests: the `UnitTests` test plan, on iOS and macOS.
- Rust tests: `cd Sources/NightPdfCore && cargo test --profile xcode-debug`.
- Memory budgets: `scripts/run-memory-tests.sh mac`, against a Release build.
  They read the whole process's footprint, so run them alone on a quiet machine.

Xcode Cloud has two workflows. Pull requests into `main` run the unit tests on
iOS and macOS; changes to `main` archive both apps and publish to TestFlight.
`ci_scripts/ci_post_clone.sh` installs the Rust toolchain and fetches the crates
and the test PDFs there. The memory tests run locally only.

## Known bugs

- A file cut off part-way can still open with the pages the core finds in it, so a reload
  can show a half-written file (the first half, and even the first 1 KB, of rotation.pdf,
  annotation-highlight.pdf and xobject-image.pdf).
- A highlight annotation that has its own appearance stream is drawn opaque and hides the text
  under it: the stream's `/BM /Multiply` is not applied against the page (annotation-highlight.pdf).
- On a two-column page a selection that starts in the gap between two lines can jump to the other
  column: `hit` with `nearest` prefers any glyph whose height spans the point, however far away it
  is horizontally (`src/text.rs`, seen on tracemonkey.pdf).
- On iPad, a long press to select a word jumps the PDF to the left side of the screen. Not
  reproduced in a test yet; it probably needs a UI test.

## License

[MIT](LICENSE). The licences of the open-source software the app includes are in
[`Sources/NightPdf/Acknowledgements.txt`](Sources/NightPdf/Acknowledgements.txt), which ships in
the app; `scripts/acknowledgements.py` writes it from Cargo's metadata.
