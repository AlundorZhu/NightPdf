#!/bin/sh
# Xcode Cloud runs this after cloning. It installs Rust, which the "Build Rust
# core" phase needs. Sources/NightPdfCore/rust-toolchain.toml pins the compiler version and the
# Apple targets; rustup installs exactly those.
set -eu

repo="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/.." && pwd)}"
cargo_home="${CARGO_HOME:-$HOME/.cargo}"

if [ ! -x "$cargo_home/bin/rustup" ]; then
    curl --proto '=https' --tlsv1.2 --retry 3 -sSf https://sh.rustup.rs \
        | sh -s -- -y --profile minimal --default-toolchain none --no-modify-path
fi
export PATH="$cargo_home/bin:$PATH"

cd "$repo/Sources/NightPdfCore"
rustup toolchain install
rustup show active-toolchain
cargo fetch --locked

"$repo/scripts/fetch-test-pdfs.sh"
