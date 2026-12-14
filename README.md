# NightPdf

A PDF reader for iPhone, iPad, and Mac, made for reading in the dark.

- **Dark pages that keep their colors.** Pages invert their luminance but keep hues, so text turns light on a soft dark gray while a red line in a chart stays red; photos and other images keep their own colors.
- **Knock to scroll** (iPhone and iPad). Lay the device on a table and knock beside it: twice to scroll forward, three times to scroll back.
- **Search, contents, and page thumbnails**, with a Back button after following a link.
- **Vertical, page-by-page, or two-page layouts**, and it remembers where you left off.

No accounts, no tracking, no network access. See the [privacy policy](https://alundorzhu.github.io/NightPdf/privacy).

## Building

Open `NightPdf.xcodeproj` in Xcode 26 or later and run the `NightPdf` scheme. One target builds for iOS, iPadOS, and macOS.

PDFs are read and drawn by [hayro](https://github.com/LaurenzV/hayro), in the Rust crate `rust/nightpdf-core`. Building needs [rustup](https://rustup.rs); `cd rust && rustup toolchain install` installs the compiler version and Apple targets that `rust/rust-toolchain.toml` pins. The `NightPdfCore` target's "Build Rust core" phase (`scripts/build-rust.sh`) builds the crate with cargo and generates its Swift bindings with [UniFFI](https://github.com/mozilla/uniffi-rs); the bindings are written at build time, never checked in. The first build takes a few minutes longer while cargo builds hayro and the bindings generator. Xcode Cloud installs the toolchain and fetches the crates in `ci_scripts/ci_post_clone.sh`.

## Tests

- Unit tests: the `UnitTests` test plan.
- Rust tests: `cd rust && cargo test --profile xcode-debug`.
- UI tests: `scripts/run-ui-tests.sh`, which seeds the PDFs in `TestAssets/` into the simulator first.
- App Store screenshots: `scripts/take-screenshots.sh`.

## To do

- Move search into the Rust core (scanning, matching, ordering from the reader's page, wrap-around, snippets), exposed to Swift as an async pull, e.g. `await search.nextUpdate()` in a loop. Swift keeps the field, the counter, the results list and the highlights.

## License

[MIT](LICENSE). The licences of the open-source software the app includes are in [`NightPdf/Acknowledgements.txt`](NightPdf/Acknowledgements.txt), which ships in the app; `scripts/acknowledgements.py` writes it from Cargo's metadata.
