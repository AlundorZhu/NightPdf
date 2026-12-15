#!/bin/zsh
# Builds NightPdf, seeds the test PDFs into the simulator, and runs the UI tests.
# Usage: scripts/run-ui-tests.sh [simulator name] [screenshot dir]
#   (shuts the simulator down afterwards if it booted it)
#        scripts/run-ui-tests.sh all [screenshot dir]
#   `all` builds once, then runs on "iPhone 17 Pro" and "iPad Pro 11-inch (M5)" in turn
#   (screenshots in <dir>/iphone and <dir>/ipad), shuts down the simulators it booted,
#   and fails if either run failed.
#        scripts/run-ui-tests.sh device <device id> [screenshot dir]
#   builds for a connected iPhone or iPad (automatic signing), installs the app, copies the
#   test PDFs into its Documents folder with devicectl and runs there; screenshots are
#   written to the test runner's tmp folder on the device and copied back afterwards.
# Env: ONLY=<test identifiers> runs just those (space-separated); CONFIG=Release builds Release.
#      DERIVED=<dir> moves DerivedData (default build/DerivedData).
#      EDGE_PDF=<file> is seeded as "Edge Cases.pdf" (default Tests/Assets/edge-cases.pdf).
#      UI_ARGS="<args>" are appended to the app's launch arguments (space-separated).
#      NIGHTPDF_CARGO_TARGET_DIR, when set, is passed to xcodebuild for the Rust build.
# The performance and memory-scenario tests are skipped unless ONLY selects them (see
# run-perf-tests.sh, run-memory-tests.sh).
set -euo pipefail

# Paths given relative to where the script was started from, before moving to the repo.
absolute() { [[ -z "$1" || "$1" == /* ]] && print -r -- "$1" || print -r -- "$PWD/$1"; }
DEVICE="${1:-iPhone 17 Pro}"
if [[ $DEVICE == device ]]; then
    PHYSICAL="${2:?usage: scripts/run-ui-tests.sh device <device id> [screenshot dir]}"
    SHOTS="$(absolute "${3:-}")"
else
    SHOTS="$(absolute "${2:-}")"
fi
[[ -n "${DERIVED:-}" ]] && DERIVED="$(absolute "$DERIVED")"
[[ -n "${EDGE_PDF:-}" ]] && EDGE_PDF="$(absolute "$EDGE_PDF")"
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-Debug}"
DERIVED="${DERIVED:-build/DerivedData}"
EDGE_PDF="${EDGE_PDF:-Tests/Assets/edge-cases.pdf}"
SETTINGS=()
[[ -n "${NIGHTPDF_CARGO_TARGET_DIR:-}" ]] && SETTINGS=(NIGHTPDF_CARGO_TARGET_DIR="$NIGHTPDF_CARGO_TARGET_DIR")
# The plan also builds the unit tests, whose @testable import needs a testable app in Release too.
[[ $CONFIG == Release ]] && SETTINGS+=(ENABLE_TESTABILITY=YES)
export TEST_RUNNER_NIGHTPDF_EXTRA_ARGS="${UI_ARGS:-}"
if [[ -n "${ONLY:-}" ]]; then SELECT=(); for TEST in ${=ONLY}; do SELECT+=(-only-testing:"$TEST"); done
else SELECT=(-skip-testing:NightPdfUITests/PerformanceTests -skip-testing:NightPdfUITests/MemoryScenarioTests); fi

[[ -f Tests/Assets/large.pdf ]] || swift Tests/Assets/tools/make-large-pdf.swift

udid() { xcrun simctl list devices available | grep -F "$1 (" | tail -1 | grep -oE '[0-9A-F-]{36}'; }

# Boots a simulator; prints "booted" when this call started it.
boot() {
    if xcrun simctl list devices | grep -F "$1" | grep -q "(Booted)"; then
        print already
    else
        xcrun simctl boot "$1" >/dev/null 2>&1 || true
        print booted
    fi
    xcrun simctl bootstatus "$1" -b >/dev/null
}

# Installs the built app on a simulator and copies the test PDFs into its Documents folder.
seed() {
    xcrun simctl install "$1" "$DERIVED/Build/Products/$CONFIG-iphonesimulator/NightPdf.app"
    local docs="$(xcrun simctl get_app_container "$1" com.alundor.NightPdf data)/Documents"
    mkdir -p "$docs"
    cp Tests/Assets/sample.pdf "$docs/Sample Paper.pdf"
    cp "$EDGE_PDF" "$docs/Edge Cases.pdf"
    cp Tests/Assets/large.pdf "$docs/Large.pdf"
}

# Runs the built tests on a simulator, with screenshots in $2 when given.
run_tests() {
    if [[ -n "$2" ]]; then
        mkdir -p "$2"
        export TEST_RUNNER_NIGHTPDF_SCREENSHOTS="$2"
    else
        unset TEST_RUNNER_NIGHTPDF_SCREENSHOTS
    fi
    xcodebuild -project NightPdf.xcodeproj -scheme NightPdf -testPlan AllTests -configuration "$CONFIG" \
        -destination "id=$1" -derivedDataPath "$DERIVED" "${SETTINGS[@]}" test-without-building "${SELECT[@]}"
}

if [[ $DEVICE == device ]]; then
    xcodebuild -project NightPdf.xcodeproj -scheme NightPdf -testPlan AllTests -configuration "$CONFIG" \
        -destination "id=$PHYSICAL" -derivedDataPath "$DERIVED" "${SETTINGS[@]}" build-for-testing -quiet
    xcrun devicectl device install app --device "$PHYSICAL" "$DERIVED/Build/Products/$CONFIG-iphoneos/NightPdf.app" \
        >/dev/null
    for SOURCE NAME in Tests/Assets/sample.pdf "Sample Paper.pdf" "$EDGE_PDF" "Edge Cases.pdf" Tests/Assets/large.pdf Large.pdf; do
        xcrun devicectl device copy to --device "$PHYSICAL" --domain-type appDataContainer \
            --domain-identifier com.alundor.NightPdf --source "$SOURCE" --destination "Documents/$NAME" >/dev/null
    done
    # A relative screenshot folder is in the test runner's tmp folder (see snap(_:)).
    FOLDER="shots-$(date +%s)"
    if [[ -n "$SHOTS" ]]; then export TEST_RUNNER_NIGHTPDF_SCREENSHOTS="$FOLDER"; else unset TEST_RUNNER_NIGHTPDF_SCREENSHOTS; fi
    STATUS=0
    xcodebuild -project NightPdf.xcodeproj -scheme NightPdf -testPlan AllTests -configuration "$CONFIG" \
        -destination "id=$PHYSICAL" -derivedDataPath "$DERIVED" "${SETTINGS[@]}" test-without-building "${SELECT[@]}" \
        || STATUS=$?
    if [[ -n "$SHOTS" ]]; then
        mkdir -p "$SHOTS"
        xcrun devicectl device copy from --device "$PHYSICAL" --domain-type appDataContainer \
            --domain-identifier com.alundor.NightPdfUITests.xctrunner --source "tmp/$FOLDER" --destination "$SHOTS" \
            >/dev/null || print "No screenshots to copy back"
    fi
    exit $STATUS
fi

if [[ $DEVICE == all ]]; then
    xcodebuild -project NightPdf.xcodeproj -scheme NightPdf -testPlan AllTests -configuration "$CONFIG" \
        -destination "generic/platform=iOS Simulator" -derivedDataPath "$DERIVED" "${SETTINGS[@]}" \
        build-for-testing -quiet
    FAILED=()
    for NAME FOLDER in "iPhone 17 Pro" iphone "iPad Pro 11-inch (M5)" ipad; do
        ID=$(udid "$NAME")
        STATE=$(boot "$ID")
        print "=== $NAME ($ID) ==="
        seed "$ID"
        run_tests "$ID" "${SHOTS:+$SHOTS/$FOLDER}" || FAILED+=("$NAME")
        [[ $STATE == booted ]] && xcrun simctl shutdown "$ID"
    done
    if (( ${#FAILED} )); then
        print "UI tests failed on: ${(j:, :)FAILED}"
        exit 1
    fi
    print "UI tests passed on both devices"
    exit 0
fi

UDID=$(udid "$DEVICE")
STATE=$(boot "$UDID")
STATUS=0
xcodebuild -project NightPdf.xcodeproj -scheme NightPdf -testPlan AllTests -configuration "$CONFIG" -destination "id=$UDID" \
    -derivedDataPath "$DERIVED" "${SETTINGS[@]}" build-for-testing -quiet || STATUS=$?
(( STATUS )) || seed "$UDID"
(( STATUS )) || run_tests "$UDID" "$SHOTS" || STATUS=$?
[[ $STATE == booted ]] && xcrun simctl shutdown "$UDID"
exit $STATUS
