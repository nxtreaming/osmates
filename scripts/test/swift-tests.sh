#!/bin/sh
# Usage: scripts/test/swift-tests.sh unit|repository|timing|fuzz-corpus|agent-packages
# Runs one part of the tests, the package's parts on the build make test-build made. Each swift test runs under a
# deadline (with-deadline.sh) and writes Swift Testing's events to .build/test-results/<run>.jsonl, beside the samples
# of a run that passed its deadline: they name the tests a hung or ended run was in.
set -u

results=${CURDIR:?}/.build/test-results
package=${PACKAGE:-Packages/OSMatesKit}
agent=${AGENT:-osmates-agent}
mkdir -p "$results"
export SAMPLE_DIR="$results"

# run <seconds> <run> <swift test argument>...
run() {
    seconds=$1
    events="$results/$2.jsonl"
    shift 2
    rm -f "$events"
    scripts/test/with-deadline.sh "$seconds" swift test "$@" --event-stream-version 0 \
        --event-stream-output-path "$events"
}

case ${1:-} in
unit)
    # Every run goes before any fails. Started all at once on CI's 3 cores, the tests of the last two targets queue
    # behind each other past the bounds of their waits. The hardware encoder's suites run in a process of their own:
    # VideoToolbox's first low-latency session lists the cameras through CoreMediaIO, whose answer a hosted runner
    # may never send, and every later session of that process waits behind it. A second process asks again
    # (testing.md).
    failed=0
    run 1200 unit --package-path "$package" --skip-build --skip OSMatesApplicationTests --skip OSMatesHypervisorTests \
        --skip FuzzTests --skip RepositoryChecks --skip LowLatencyEncoderTests --skip RendererFramesTests || failed=$?
    encoder() {
        run 240 "$1" --package-path "$package" --skip-build --filter 'LowLatencyEncoderTests|RendererFramesTests'
    }
    encoder encoder || encoder encoder-again || failed=$?
    export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=24
    run 480 application-hypervisor --package-path "$package" --skip-build \
        --filter 'OSMatesApplicationTests|OSMatesHypervisorTests' --skip FuzzTests || failed=$?
    exit "$failed"
    ;;
repository)
    run 300 repository --package-path "$package" --skip-build --filter RepositoryChecks
    ;;
timing)
    export OSMATES_TIMING=1 OSMATES_ACTIVITY_TIMING="$results/activity-timing.txt"
    run 600 timing --package-path "$package" --skip-build --filter 'ActivityTableTimingTests|marksFiveThousandFiles'
    ;;
fuzz-corpus)
    # The backtracer only here: in the other runs it upsets exit tests and the output of macOS tools (testing.md).
    export SWIFT_BACKTRACE=enable=yes
    run 1200 fuzz --package-path "$package" --skip-build --filter FuzzTests
    ;;
agent-packages)
    # Their builds count in their deadlines.
    run 900 capture --package-path "$agent/macos/capture" --scratch-path "$agent/target/macos-capture" || exit
    run 900 metal --package-path scripts/test/metal-probe --scratch-path "$CURDIR/.build/metal-probe/build"
    ;;
*)
    echo "usage: $0 unit|repository|timing|fuzz-corpus|agent-packages" >&2
    exit 64
    ;;
esac
