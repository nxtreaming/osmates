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
# Both runs go before either fails the step.
failed=0
$deadline 3000 $package_test --skip OSMatesIntegrationTests --skip FuzzTests --skip OSMatesApplicationTests \
	$events "$results/unit.jsonl" || failed=$?
# Stopgap until wave 3 of the test cleanup puts the runner's waits on injected clocks: started all at once, the target's
# 3,300 tests queue behind each other's turns and 20 ms heartbeats, and a 3-core runner takes their 10 and 30 s waits
# past their limits.
SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=24 $deadline 1200 $package_test --filter OSMatesApplicationTests \
	$events "$results/application.jsonl" || failed=$?
[ "$failed" -eq 0 ] || exit "$failed"
OSMATES_TIMING=1 OSMATES_ACTIVITY_TIMING=$CURDIR/$PACKAGE/.build/activity-timing.txt \
	$deadline 600 $package_test --filter 'ActivityTableTimingTests|marksFiveThousandFiles' $events "$results/timing.jsonl"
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
