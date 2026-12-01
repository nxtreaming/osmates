#!/bin/sh
# Runs unit tests, isolated timing and fuzz checks, and the scripts’ checks.
set -e

swift test --package-path $PACKAGE --skip OSMatesIntegrationTests --skip FuzzTests
OSMATES_ACTIVITY_TIMING=$CURDIR/$PACKAGE/.build/activity-timing.txt \
	swift test --package-path $PACKAGE --filter ActivityTableTimingTests
SWIFT_BACKTRACE=enable=yes swift test --package-path $PACKAGE --filter FuzzTests
(cd $AGENT && cargo test --locked)
swift test --package-path $AGENT/macos/capture --scratch-path $AGENT/target/macos-capture
swift test --package-path scripts/test/metal-probe --scratch-path $CURDIR/.build/metal-probe/build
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
