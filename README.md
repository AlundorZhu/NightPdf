# NightPdf

A PDF reader for iPhone, iPad, and Mac, made for reading in the dark.

- **Dark pages that keep their colors.** Pages invert their luminance but keep
  hues, so text turns light on a soft dark gray while a red line in a chart
  stays red; photos and other images keep their own colors.
- **Knock to scroll** (iPhone and iPad). Lay the device on a table and knock
  beside it: twice to scroll forward, three times to scroll back.
- **Search and contents**, with a Back button after following a link. On iPhone
  and iPad, swipe from the left edge for the contents.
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
| `Sources/NightPdf/Core` | The open document: the Rust core's, with its bytes and async calls bridged to Swift |
| `Sources/NightPdf/Viewer` | The document view: tiled page layers, zoom and scrolling, selection, accessibility |
| `Sources/NightPdf/Reader` | The reader around it: bars and menus, search, contents, knock to scroll, settings |
| `Sources/NightPdf/App`, `Sources/NightPdf/Support` | The app's entry point, file watching, logging |
| `Sources/NightPdfCore/nightpdf-core` | The logic, exposed to Swift through UniFFI: rendering and night colors, page layout, zoom and scroll positions, page text and selection, search and its results list, links, outline, annotations |
| `Sources/NightPdfCore/vendor` | hayro and hayro-interpret 0.10.0 with this app's changes |
| `Tests` | Unit tests, the test plan, and test PDFs (`Tests/Assets`) |
| `scripts` | The Rust build phase, the Mac memory test runner, acknowledgements |
| `ci_scripts` | Xcode Cloud's post-clone script; Xcode Cloud only looks for it beside the project |
| `AppStore`, `docs` | The store listing, and the site with the privacy policy |

Logic goes in the Rust core; Swift has the views, gestures and system services,
including knock detection. The core runs on [rayon](https://github.com/rayon-rs/rayon),
one thread per processor core.

`vendor/hayro` and `vendor/hayro-interpret` in `Sources/NightPdfCore` are the
published 0.10.0 sources with a patch each, and `Cargo.toml` there points the
two crates at them.
The patches add glyph emboldening, byte counting in the glyph cache, where
images were drawn (night mode leaves them in their own colors), the bits per component of raster images,
and form groups that need no layer drawn straight onto the page (so their blend modes apply to it).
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

- On a two-column page a selection that starts inside a figure, away from its labels, can go to
  the other column: `hit` with `nearest` picks the nearest line, which there can be the other
  column's text (`src/text.rs`, seen in tracemonkey.pdf's figures and charts).

## License

[MIT](LICENSE). The licences of the open-source software the app includes are in
[`Sources/NightPdf/Acknowledgements.txt`](Sources/NightPdf/Acknowledgements.txt), which ships in
the app; `scripts/acknowledgements.py` writes it from Cargo's metadata.
