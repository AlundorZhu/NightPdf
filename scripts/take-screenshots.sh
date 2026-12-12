#!/bin/zsh
# Captures the App Store screenshots into AppStore/screenshots/<device>/.
# Usage: scripts/take-screenshots.sh [simulator name ...]
# Defaults to the two sizes App Store Connect requires: the medium-display iPhone and 13" iPad.
# Env: DERIVED=<dir> moves DerivedData (default build/DerivedData).
#      SHOWCASE_PDF=<file> is seeded instead of AppStore/showcase.pdf (which is then not built).
#      UI_ARGS="<args>" are appended to the app's launch arguments (space-separated).
#      NIGHTPDF_CARGO_TARGET_DIR, when set, is passed to xcodebuild for the Rust build.
set -euo pipefail
cd "$(dirname "$0")/.."

DEVICES=("$@")
(( ${#DEVICES} )) || DEVICES=("iPhone 17 Pro" "iPad Pro 13-inch (M5)")
DERIVED="${DERIVED:-build/DerivedData}"
SETTINGS=()
[[ -n "${NIGHTPDF_CARGO_TARGET_DIR:-}" ]] && SETTINGS=(NIGHTPDF_CARGO_TARGET_DIR="$NIGHTPDF_CARGO_TARGET_DIR")
export TEST_RUNNER_NIGHTPDF_EXTRA_ARGS="${UI_ARGS:-}"

if [[ -z "${SHOWCASE_PDF:-}" ]]; then
    SHOWCASE_PDF=AppStore/showcase.pdf
    [[ -f $SHOWCASE_PDF ]] || (cd AppStore && pdflatex -interaction=batchmode showcase.tex && pdflatex -interaction=batchmode showcase.tex)
fi

xcodebuild -project NightPdf.xcodeproj -scheme NightPdf -testPlan AllTests -configuration Debug \
    -destination "generic/platform=iOS Simulator" -derivedDataPath "$DERIVED" "${SETTINGS[@]}" build-for-testing -quiet

for DEVICE in "${DEVICES[@]}"; do
    UDID=$(xcrun simctl list devices available | grep -F "$DEVICE (" | tail -1 | grep -oE '[0-9A-F-]{36}')
    xcrun simctl boot "$UDID" 2>/dev/null || true
    xcrun simctl bootstatus "$UDID" -b >/dev/null
    xcrun simctl status_bar "$UDID" override --time "9:41" --dataNetwork wifi --wifiBars 3 \
        --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100

    xcrun simctl install "$UDID" "$DERIVED/Build/Products/Debug-iphonesimulator/NightPdf.app"
    DOCS="$(xcrun simctl get_app_container "$UDID" com.alundor.NightPdf data)/Documents"
    mkdir -p "$DOCS"
    cp "$SHOWCASE_PDF" "$DOCS/How Owls See in the Dark.pdf"

    SHOTS="AppStore/screenshots/$DEVICE"
    rm -rf "$SHOTS" && mkdir -p "$SHOTS"
    # Dark captures 1-5; a second light pass captures 6-light.
    for APPEARANCE in dark light; do
        xcrun simctl ui "$UDID" appearance "$APPEARANCE"
        [[ $APPEARANCE == light ]] && export TEST_RUNNER_NIGHTPDF_LIGHT=1
        TEST_RUNNER_NIGHTPDF_APPSTORE=1 TEST_RUNNER_NIGHTPDF_SCREENSHOTS="$(cd "$SHOTS" && pwd)" \
            xcodebuild -project NightPdf.xcodeproj -scheme NightPdf -testPlan AllTests -configuration Debug \
            -destination "id=$UDID" -derivedDataPath "$DERIVED" "${SETTINGS[@]}" test-without-building \
            -only-testing:NightPdfUITests/AppStoreScreenshots -quiet
    done
    unset TEST_RUNNER_NIGHTPDF_LIGHT
    xcrun simctl status_bar "$UDID" clear
done
