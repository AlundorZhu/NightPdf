#!/bin/zsh
# Runs the performance tests against a Release build.
# Usage: scripts/run-perf-tests.sh [simulator name]
# Env: ONLY=NightPdfUITests/PerformanceTests/<test> runs one test; DERIVED, EDGE_PDF, UI_ARGS and
#      NIGHTPDF_CARGO_TARGET_DIR pass through to run-ui-tests.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=Release ONLY="${ONLY:-NightPdfUITests/PerformanceTests}" exec scripts/run-ui-tests.sh "$@"
