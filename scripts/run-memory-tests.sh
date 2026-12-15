#!/bin/zsh
# Runs the memory budgets against a Release build: the hosted suites (Tests/NightPdfTests/MemoryTests*.swift,
# the document view in the test host) and the scenarios on the real app (Tests/NightPdfUITests/MemoryTests.swift).
# Usage: scripts/run-memory-tests.sh [simulator name | all]   hosted iOS suite + app scenarios
#        scripts/run-memory-tests.sh device <device id>        the same on a connected iPhone or iPad
#        scripts/run-memory-tests.sh mac                       hosted Mac suite, one test host per test
# Env: ONLY=<test identifiers> runs just those; MEMLOG=<file> appends every reading to a file
#      (not on a device, whose tests can't write to this Mac: read the MEM lines in the output);
#      DERIVED, EDGE_PDF, UI_ARGS and NIGHTPDF_CARGO_TARGET_DIR pass through to run-ui-tests.sh
#      (DERIVED and NIGHTPDF_CARGO_TARGET_DIR also to the Mac run).
# The hosted suites read the whole process's footprint, so they are off unless
# NIGHTPDF_MEMORY_TESTS is set (here), and never run beside the other unit tests.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -n "${MEMLOG:-}" ]] && export TEST_RUNNER_NIGHTPDF_MEMLOG="${MEMLOG:A}"
export TEST_RUNNER_NIGHTPDF_MEMORY_TESTS=1
if [[ "${1:-}" == mac ]]; then
    # Unsandboxed, so the test host can write MEMLOG and NIGHTPDF_MEMSHOTS where asked.
    SETTINGS=(ENABLE_TESTABILITY=YES ENABLE_APP_SANDBOX=NO)
    [[ -n "${NIGHTPDF_CARGO_TARGET_DIR:-}" ]] && SETTINGS+=(NIGHTPDF_CARGO_TARGET_DIR="$NIGHTPDF_CARGO_TARGET_DIR")
    XCODE=(xcodebuild -project NightPdf.xcodeproj -scheme NightPdf -testPlan UnitTests -configuration Release
           -destination "platform=macOS" -derivedDataPath "${DERIVED:-build/DerivedData}" "${SETTINGS[@]}")
    "${XCODE[@]}" build-for-testing -quiet
    # One test host per test: memory the allocator keeps from one test and hands back during the
    # next would make the next one's readings low (or negative).
    TESTS=(${=${ONLY:-}})
    if (( ! ${#TESTS} )); then
        for NAME in 'scrollEndToEnd(_:)' 'zoomCycles(_:)' 'twoUp(_:)' 'pageByPage()' \
                    'selectAllAndScroll()' 'resizeRepeatedly()' 'reopenTenTimes()'; do
            TESTS+=(NightPdfTests/MacMemoryTests/$NAME)
        done
        TESTS+=(NightPdfTests/WindowLifetimeMemoryTests)
    fi
    FAILED=()
    for TEST in $TESTS; do
        "${XCODE[@]}" test-without-building -only-testing:"$TEST" || FAILED+=("$TEST")
    done
    if (( ${#FAILED} )); then
        print "Mac memory tests failed: ${(j:, :)FAILED}"
        exit 1
    fi
    print "Mac memory tests passed"
    exit 0
fi
CONFIG=Release ONLY="${ONLY:-NightPdfTests/IOSMemoryTests NightPdfUITests/MemoryScenarioTests}" exec scripts/run-ui-tests.sh "$@"
