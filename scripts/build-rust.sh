#!/bin/bash
# Xcode "Build Rust core" phase: builds rust/nightpdf-core for the platform and
# architectures being built and leaves one (fat) static library at
# $DERIVED_FILE_DIR/rust/libnightpdf_core.a, which OTHER_LDFLAGS links.
#
# Runs on every build; cargo's own fingerprints make a no-op build take well
# under a second, and the library is only replaced when its bytes change, so an
# unchanged Rust core never forces a relink.
#
# Rust is always optimized: Xcode Debug uses the `xcode-debug` profile
# (opt-level 3, no LTO, incremental), Release uses `release` (fat LTO).
# Set NIGHTPDF_CARGO_TARGET_DIR (build setting or environment) to move cargo's
# output; the default is rust/target, shared by all Xcode builds and previews.
# NIGHTPDF_RUST_PROFILE overrides the cargo profile (for size or speed experiments).

set -euo pipefail

rust_dir="$PROJECT_DIR/rust"
out_dir="$DERIVED_FILE_DIR/rust"
out_lib="$out_dir/libnightpdf_core.a"
target_dir="${NIGHTPDF_CARGO_TARGET_DIR:-$rust_dir/target}"

case "$CONFIGURATION" in
    Release) profile=release ;;
    *) profile=xcode-debug ;;
esac
profile="${NIGHTPDF_RUST_PROFILE:-$profile}"

case "$PLATFORM_NAME" in
    macosx) env_vars=(MACOSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET") ;;
    *) env_vars=(IPHONEOS_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET") ;;
esac
target_args=()
libs=()
for arch in $ARCHS; do
    case "$PLATFORM_NAME/$arch" in
        macosx/arm64) triple=aarch64-apple-darwin ;;
        macosx/x86_64) triple=x86_64-apple-darwin ;;
        iphoneos/arm64) triple=aarch64-apple-ios ;;
        iphonesimulator/arm64) triple=aarch64-apple-ios-sim ;;
        *) echo "error: no Rust target for $PLATFORM_NAME $arch"; exit 1 ;;
    esac
    target_args+=(--target "$triple")
    libs+=("$target_dir/$triple/$profile/libnightpdf_core.a")
done

cargo_home="${CARGO_HOME:-$HOME/.cargo}"
search_path="$cargo_home/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
if ! PATH="$search_path" command -v cargo >/dev/null; then
    echo "error: cargo not found. Install Rust from https://rustup.rs (rust/rust-toolchain.toml picks the version)."
    exit 1
fi
if [ -n "${RUSTUP_HOME:-}" ]; then env_vars+=(RUSTUP_HOME="$RUSTUP_HOME"); fi

# rustup picks the toolchain from the working directory, not --manifest-path.
cd "$rust_dir"

# A clean environment: Xcode exports SDKROOT, CC, LD, ARCHS and more for the
# app's platform, and cargo would apply them to host build scripts too.
# One cargo run builds every architecture in parallel; errors are rewritten to
# absolute "path:line:col: error:" lines so Xcode lists them as issues.
env -i \
    HOME="$HOME" \
    PATH="$search_path" \
    TMPDIR="${TMPDIR:-/tmp}" \
    DEVELOPER_DIR="$DEVELOPER_DIR" \
    CARGO_HOME="$cargo_home" \
    "${env_vars[@]}" \
    cargo build \
        --manifest-path "$rust_dir/Cargo.toml" \
        --package nightpdf-core \
        --locked \
        --profile "$profile" \
        "${target_args[@]}" \
        --target-dir "$target_dir" \
        --message-format short \
    2>&1 | sed -E "s#^([^/ ][^ :]*\.rs):([0-9]+):([0-9]+): (error|warning)(\[[A-Za-z0-9_]+\])?:#$rust_dir/\1:\2:\3: \4:#"

# cargo leaves an up-to-date library untouched: if the same libraries are no
# newer than the stamp written after the last copy, there's nothing to do.
stamp="$out_dir/sources.txt"
stale=0
if [ ! -f "$out_lib" ] || [ "$(cat "$stamp" 2>/dev/null)" != "${libs[*]}" ]; then stale=1; fi
for lib in "${libs[@]}"; do
    if [ "$lib" -nt "$stamp" ]; then stale=1; fi
done
[ "$stale" -eq 1 ] || exit 0

mkdir -p "$out_dir"
staged="$out_lib.staged"
if [ "${#libs[@]}" -eq 1 ]; then
    cp "${libs[0]}" "$staged"
else
    lipo -create "${libs[@]}" -output "$staged"
fi
if cmp -s "$staged" "$out_lib"; then
    rm "$staged"
else
    mv "$staged" "$out_lib"
fi
printf '%s' "${libs[*]}" > "$stamp"
