#!/bin/bash
# Xcode "Build Rust core" phase of the NightPdfCore target. Builds Sources/NightPdfCore/nightpdf-core
# for the platform and architectures being built, then writes the UniFFI Swift
# bindings for it:
#   $BUILT_PRODUCTS_DIR/libnightpdf_core.a           the (fat) Rust library; the app links it
#   $DERIVED_FILE_DIR/NightPdfCore.swift             compiled into the NightPdfCore module
#   $BUILT_PRODUCTS_DIR/NightPdfCoreFFI/             the C side of the bindings (header + module map)
#
# Runs on every build; cargo's fingerprints make a no-op build take well under a
# second, and every output is only replaced when its bytes change, so an
# unchanged Rust core never forces a recompile or relink.
#
# Rust is always optimized: Xcode Debug uses the `xcode-debug` profile
# (opt-level 3, no LTO, incremental), Release uses `release` (fat LTO).
# Set NIGHTPDF_CARGO_TARGET_DIR (build setting or environment) to move cargo's
# output; the default is Sources/NightPdfCore/target, shared by all Xcode builds and previews.
# NIGHTPDF_RUST_PROFILE overrides the cargo profile (for size or speed experiments).

set -euo pipefail

rust_dir="$PROJECT_DIR/Sources/NightPdfCore"
target_dir="${NIGHTPDF_CARGO_TARGET_DIR:-$rust_dir/target}"
out_lib="$BUILT_PRODUCTS_DIR/libnightpdf_core.a"
out_swift="$DERIVED_FILE_DIR/NightPdfCore.swift"
out_ffi="$BUILT_PRODUCTS_DIR/NightPdfCoreFFI"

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
    echo "error: cargo not found. Install Rust from https://rustup.rs (Sources/NightPdfCore/rust-toolchain.toml picks the version)."
    exit 1
fi
base_env=(HOME="$HOME" PATH="$search_path" TMPDIR="${TMPDIR:-/tmp}" DEVELOPER_DIR="$DEVELOPER_DIR" CARGO_HOME="$cargo_home")
if [ -n "${RUSTUP_HOME:-}" ]; then base_env+=(RUSTUP_HOME="$RUSTUP_HOME"); fi

# rustup picks the toolchain from the working directory, not --manifest-path.
cd "$rust_dir"

# Clean environments: Xcode exports SDKROOT, CC, LD, ARCHS and more for the
# app's platform, and cargo would apply them to host builds too. Errors are
# rewritten to absolute "path:line:col: error:" lines so Xcode lists them.
issues() {
    sed -E "s#^([^/ ][^ :]*\.rs):([0-9]+):([0-9]+): (error|warning)(\[[A-Za-z0-9_]+\])?:#$rust_dir/\1:\2:\3: \4:#"
}
env -i "${base_env[@]}" "${env_vars[@]}" \
    cargo build --package nightpdf-core --locked --profile "$profile" "${target_args[@]}" \
        --target-dir "$target_dir" --message-format short 2>&1 | issues
# The bindings generator is a host tool: no deployment target, no --target.
env -i "${base_env[@]}" \
    cargo build --package uniffi-bindgen --locked --profile bindgen \
        --target-dir "$target_dir" --message-format short 2>&1 | issues

# Replaces $2 with $1 only when the bytes differ, so Xcode sees no change otherwise.
install_if_changed() {
    mkdir -p "$(dirname "$2")"
    if cmp -s "$1" "$2"; then rm "$1"; else mv "$1" "$2"; fi
}

# Nothing to do when the libraries are no newer than the stamp of the last run.
stamp="$DERIVED_FILE_DIR/rust-sources.txt"
stale=0
for out in "$out_lib" "$out_swift" "$out_ffi/NightPdfCoreFFI.h" "$out_ffi/module.modulemap"; do
    [ -f "$out" ] || stale=1
done
if [ "$(cat "$stamp" 2>/dev/null)" != "${libs[*]}" ]; then stale=1; fi
for lib in "${libs[@]}"; do
    if [ "$lib" -nt "$stamp" ]; then stale=1; fi
done
[ "$stale" -eq 1 ] || exit 0

mkdir -p "$DERIVED_FILE_DIR" "$out_ffi"
if [ "${#libs[@]}" -eq 1 ]; then
    cp "${libs[0]}" "$out_lib.staged"
else
    lipo -create "${libs[@]}" -output "$out_lib.staged"
fi
install_if_changed "$out_lib.staged" "$out_lib"

# Library mode: the generator reads the API from the library's UniFFI metadata
# (every slice has the same) and Sources/NightPdfCore/nightpdf-core/uniffi.toml. Every exported
# type is in nightpdf-core, so cargo metadata needn't resolve dependencies.
generated="$DERIVED_FILE_DIR/uniffi"
rm -rf "$generated"
env -i "${base_env[@]}" "$target_dir/bindgen/uniffi-bindgen-swift" \
    --swift-sources --headers --modulemap --metadata-no-deps \
    --module-name NightPdfCoreFFI --modulemap-filename module.modulemap \
    "${libs[0]}" "$generated"
install_if_changed "$generated/NightPdfCore.swift" "$out_swift"
install_if_changed "$generated/NightPdfCoreFFI.h" "$out_ffi/NightPdfCoreFFI.h"
install_if_changed "$generated/module.modulemap" "$out_ffi/module.modulemap"
printf '%s' "${libs[*]}" > "$stamp"
