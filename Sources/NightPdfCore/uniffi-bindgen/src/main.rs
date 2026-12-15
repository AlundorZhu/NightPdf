//! Writes the Swift bindings of nightpdf-core; scripts/build-rust.sh runs it.

fn main() {
    uniffi::uniffi_bindgen_swift()
}
