#!/bin/zsh
# Builds NightPdf, seeds the test PDFs into the simulator, and runs the UI tests.
# Usage: scripts/run-ui-tests.sh [simulator name] [screenshot dir]
# Env: ONLY=<test identifier> runs just that test; CONFIG=Release builds Release.
#      DERIVED=<dir> moves DerivedData (default build/DerivedData).
#      EDGE_PDF=<file> is seeded as "Edge Cases.pdf" (default TestAssets/edge-cases.pdf).
#      UI_ARGS="<args>" are appended to the app's launch arguments (space-separated).
#      NIGHTPDF_CARGO_TARGET_DIR, when set, is passed to xcodebuild for the Rust build.
# The performance tests are skipped unless ONLY selects them (see run-perf-tests.sh).
set -euo pipefail
cd "$(dirname "$0")/.."

DEVICE="${1:-iPhone 17 Pro}"
SHOTS="${2:-}"
CONFIG="${CONFIG:-Debug}"
DERIVED="${DERIVED:-build/DerivedData}"
EDGE_PDF="${EDGE_PDF:-TestAssets/edge-cases.pdf}"
SETTINGS=()
[[ -n "${NIGHTPDF_CARGO_TARGET_DIR:-}" ]] && SETTINGS=(NIGHTPDF_CARGO_TARGET_DIR="$NIGHTPDF_CARGO_TARGET_DIR")
# The plan also builds the unit tests, whose @testable import needs a testable app in Release too.
[[ $CONFIG == Release ]] && SETTINGS+=(ENABLE_TESTABILITY=YES)
export TEST_RUNNER_NIGHTPDF_EXTRA_ARGS="${UI_ARGS:-}"
UDID=$(xcrun simctl list devices available | grep -F "$DEVICE (" | tail -1 | grep -oE '[0-9A-F-]{36}')

xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b >/dev/null

[[ -f TestAssets/large.pdf ]] || swift TestAssets/tools/make-large-pdf.swift

xcodebuild -project NightPdf.xcodeproj -scheme NightPdf -testPlan AllTests -configuration "$CONFIG" -destination "id=$UDID" \
    -derivedDataPath "$DERIVED" "${SETTINGS[@]}" build-for-testing -quiet
xcrun simctl install "$UDID" "$DERIVED/Build/Products/$CONFIG-iphonesimulator/NightPdf.app"
DOCS="$(xcrun simctl get_app_container "$UDID" com.alundor.NightPdf data)/Documents"
mkdir -p "$DOCS"
cp TestAssets/sample.pdf "$DOCS/Sample Paper.pdf"
cp "$EDGE_PDF" "$DOCS/Edge Cases.pdf"
cp TestAssets/large.pdf "$DOCS/Large.pdf"

[[ -n "$SHOTS" ]] && mkdir -p "$SHOTS" && export TEST_RUNNER_NIGHTPDF_SCREENSHOTS="$(cd "$SHOTS" && pwd)"
if [[ -n "${ONLY:-}" ]]; then SELECT=(-only-testing:"$ONLY"); else SELECT=(-skip-testing:NightPdfUITests/PerformanceTests); fi
xcodebuild -project NightPdf.xcodeproj -scheme NightPdf -testPlan AllTests -configuration "$CONFIG" -destination "id=$UDID" \
    -derivedDataPath "$DERIVED" "${SETTINGS[@]}" test-without-building "${SELECT[@]}"
