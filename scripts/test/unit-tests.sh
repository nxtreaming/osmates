#!/bin/sh
# Runs unit tests, isolated timing and fuzz checks, and the scripts’ checks.
set -e

# The events and samples in .build/test-results name the tests a hung or ended run was in.
results=${CURDIR:?}/.build/test-results
rm -rf "$results"
mkdir -p "$results"
export SAMPLE_DIR="$results"
deadline=scripts/test/with-deadline.sh
events="--event-stream-version 0 --event-stream-output-path"
package_test="swift test --package-path $PACKAGE --skip-build"

swift build --package-path $PACKAGE --build-tests
# The screenshot suites draw in make test-render.
$deadline 3000 $package_test --skip OSMatesIntegrationTests --skip FuzzTests --skip "${SCREENSHOT_SUITES:?}" \
	$events "$results/unit.jsonl"
OSMATES_ACTIVITY_TIMING=$CURDIR/$PACKAGE/.build/activity-timing.txt \
	$deadline 600 $package_test --filter ActivityTableTimingTests $events "$results/timing.jsonl"
# The backtracer only here: in the other runs it upsets exit tests and the output of macOS tools (testing.md).
SWIFT_BACKTRACE=enable=yes $deadline 1200 $package_test --filter FuzzTests $events "$results/fuzz.jsonl"
(cd $AGENT && cargo test --locked)
$deadline 900 swift test --package-path $AGENT/macos/capture --scratch-path $AGENT/target/macos-capture \
	$events "$results/capture.jsonl"
$deadline 900 swift test --package-path scripts/test/metal-probe --scratch-path $CURDIR/.build/metal-probe/build \
	$events "$results/metal.jsonl"
scripts/test/test-appcast.sh
scripts/test/test-cask.sh
scripts/test/test-release.sh
scripts/test/test-announce.sh
scripts/test/test-check-interface.sh
scripts/test/test-benchmark.sh
scripts/test/test-sdk-python.sh
scripts/test/test-sdk-typescript.sh
scripts/test/test-vagrant.sh
scripts/test/test-hermes.sh
