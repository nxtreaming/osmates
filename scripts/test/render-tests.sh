#!/bin/sh
# Draws the screenshot suites without writing PNGs, one test at a time, so that each has the main thread to itself.
set -e

results=${CURDIR:?}/.build/test-results
mkdir -p "$results"
rm -f "$results/render.jsonl"
export SAMPLE_DIR="$results"

swift build --package-path "$PACKAGE" --build-tests
scripts/test/with-deadline.sh 2400 swift test --package-path "$PACKAGE" --skip-build --no-parallel \
	--filter "${SCREENSHOT_SUITES:?}" --event-stream-version 0 --event-stream-output-path "$results/render.jsonl"
