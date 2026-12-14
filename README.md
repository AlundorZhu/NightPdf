# NightPdf

A PDF reader for iPhone, iPad, and Mac, made for reading in the dark.

- **Dark pages that keep their colors.** Pages invert their luminance but keep hues, so text turns light on a soft dark gray while a red line in a chart stays red; photos and other images keep their own colors.
- **Knock to scroll** (iPhone and iPad). Lay the device on a table and knock beside it: twice to scroll forward, three times to scroll back.
- **Search, contents, and page thumbnails**, with a Back button after following a link.
- **Vertical, page-by-page, or two-page layouts**, and it remembers where you left off.

No accounts, no tracking, no network access. See the [privacy policy](https://alundorzhu.github.io/NightPdf/privacy).

## Building

Open `NightPdf.xcodeproj` in Xcode 26 or later and run the `NightPdf` scheme. One target builds for iOS, iPadOS, and macOS.

PDFs are read and drawn by [hayro](https://github.com/LaurenzV/hayro), in the Rust crate `rust/nightpdf-core`. Building needs [rustup](https://rustup.rs); `cd rust && rustup toolchain install` installs the compiler version and Apple targets that `rust/rust-toolchain.toml` pins. The `NightPdfCore` target's "Build Rust core" phase (`scripts/build-rust.sh`) builds the crate with cargo and generates its Swift bindings with [UniFFI](https://github.com/mozilla/uniffi-rs); the bindings are written at build time, never checked in. The first build takes a few minutes longer while cargo builds hayro and the bindings generator.

## Layout

| Folder | What's in it |
|---|---|
| `NightPdf/Core` | The document: Swift types over the Rust core (pages, text, links, layout) |
| `NightPdf/Viewer` | The document view: tiled page layers, zoom and scrolling, selection, accessibility, printing |
| `NightPdf/Reader` | The reader around it: bars and menus, search, contents, knock to scroll, settings |
| `NightPdf/App`, `NightPdf/Support` | The app's entry point, file watching, logging, memory pressure |
| `rust/nightpdf-core` | Rendering, night colors, page text, links, outline and annotations, and the worker pool, exposed to Swift through UniFFI |
| `rust/vendor` | hayro and hayro-interpret 0.10.0 with this app's changes |

`rust/vendor/hayro` and `rust/vendor/hayro-interpret` are the published 0.10.0 sources with a patch each, and `rust/Cargo.toml` points the two crates there. The patches add glyph emboldening, byte counting in the glyph cache, where images were drawn (night mode leaves them in their own colors), a print mode for annotations, and the bits per component of raster images. `rust/vendor/hayro.patch` and `rust/vendor/hayro-interpret.patch` hold exactly what differs from the published crates: to move to a newer hayro, apply them to its sources.

## Tests

- Unit tests: the `UnitTests` test plan, on iOS and macOS.
- Rust tests: `cd rust && cargo test --profile xcode-debug`.
- UI tests: `scripts/run-ui-tests.sh [simulator name]`, which seeds the PDFs in `TestAssets/` into the simulator first, or `scripts/run-ui-tests.sh device <device id>` for a connected iPhone or iPad. `TestAssets/large.pdf` (1,500 pages) isn't checked in; the script generates it when it's missing.
- Memory budgets: `scripts/run-memory-tests.sh [simulator name]`, `device <device id>` or `mac`, against a Release build. They read the whole process's footprint, so run them alone on a quiet machine.
- Performance: `scripts/run-perf-tests.sh [simulator name]`.
- App Store screenshots: `scripts/take-screenshots.sh`.

Xcode Cloud has two workflows. Pull requests into `main` run the unit tests on iOS and macOS; changes to `main` archive both apps and publish to TestFlight. `ci_scripts/ci_post_clone.sh` installs the Rust toolchain and fetches the crates there. The UI, memory and performance tests run locally only.

## To do

- Move search into the Rust core (scanning, matching, ordering from the reader's page, wrap-around, snippets), exposed to Swift as an async pull, e.g. `await search.nextUpdate()` in a loop. Swift keeps the field, the counter, the results list and the highlights.

## License

[MIT](LICENSE). The licences of the open-source software the app includes are in [`NightPdf/Acknowledgements.txt`](NightPdf/Acknowledgements.txt), which ships in the app; `scripts/acknowledgements.py` writes it from Cargo's metadata.
