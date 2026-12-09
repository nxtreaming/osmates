#!/bin/sh
# Usage: scripts/test/previous-macos.sh pack | test | launch <OSMates.app>
# The host-side tests on the previous macOS, whose Xcode lacks the SDK the package builds with (ADR-0247). pack, after
# make test-build, puts the bundles of SUITES in .build/previous-macos/tests.tar.gz and this Xcode's Swift Testing in
# .build/previous-macos/testing. test runs them there, in a checkout at the same path. launch opens a Debug app and
# waits for its library window.
set -u

package=Packages/OSMatesKit
folder=.build/previous-macos
results=$PWD/.build/test-results

# <bundle> [<filter>]: disk images through diskutil and hdiutil, ISO, UDF and WIM files, imports, seeds, mount points.
SUITES='OSMatesStorageTests
OSMatesImagesTests
OSMatesDomainTests
OSMatesPlatformTests HostDiscImagesTests|DiscCommandLineTests|LaunchAgentRegistrationTests'

case ${1:-} in
pack)
    bin=$(swift build --package-path "$package" --show-bin-path) || exit
    products=$(cd "$bin" && pwd -P) || exit
    products=${products#"$PWD"/}
    platform=$(xcrun --sdk macosx --show-sdk-platform-path)/Developer
    rm -rf "$folder"
    mkdir -p "$folder/testing" || exit
    # Its overlays, such as _Testing_Foundation, load with it and have to match it.
    cp -R "$platform/Library/Frameworks/Testing.framework" "$platform/Library/Frameworks"/_Testing_*.framework \
        "$platform/usr/lib/lib_TestingInterop.dylib" "$folder/testing/" || exit
    printf '%s\n' "$products" > "$folder/products"
    # Beside the bundles: the package's libraries, resources and the helper programs some tests start.
    set -- "$folder/products"
    for bundle in $(printf '%s\n' "$SUITES" | cut -d' ' -f1); do
        set -- "$@" "$products/$bundle.xctest"
    done
    for item in "$products"/*; do
        case $item in
            *.bundle | */PackageFrameworks) set -- "$@" "$item" ;;
            *) [ -f "$item" ] && [ -x "$item" ] && set -- "$@" "$item" ;;
        esac
    done
    tar -czf "$folder/tests.tar.gz" "$@"
    ;;
test)
    tar -xzf "$folder/tests.tar.gz" || exit
    products=$PWD/$(cat "$folder/products") || exit
    testing=$PWD/$folder/testing
    developer=$(xcode-select -p)
    platform=$developer/Platforms/MacOSX.platform/Developer
    helper=$developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper
    mkdir -p "$results"
    export SAMPLE_DIR="$results"
    failed=0
    while read -r bundle filter; do
        binary=$products/$bundle.xctest/Contents/MacOS/$bundle
        events=$results/previous-macos-$bundle.jsonl
        rm -f "$events"
        set -- --event-stream-version 0 --event-stream-output-path "$events"
        [ -n "$filter" ] && set -- "$@" --filter "$filter"
        # Through env: /bin/sh, as a protected program, drops DYLD_ variables before its children see them.
        scripts/test/with-deadline.sh 600 env \
            DYLD_FRAMEWORK_PATH="$testing:$platform/Library/Frameworks:$platform/Library/PrivateFrameworks" \
            DYLD_LIBRARY_PATH="$products:$testing:$platform/usr/lib" \
            "$helper" --test-bundle-path "$binary" "$binary" --testing-library swift-testing "$@" || failed=1
    done << EOF
$SUITES
EOF
    exit "$failed"
    ;;
launch)
    app=${2:?}
    mkdir -p "$results"
    log=$results/previous-macos-launch.log
    "$app/Contents/MacOS/OSMates" -WelcomeFinished YES -ApplePersistenceIgnoreState YES > "$log" 2>&1 &
    pid=$!
    windows=
    tries=0
    until printf '%s\n' "$windows" | tr ',' '\n' | grep -qx ' *library'; do
        if [ "$tries" -ge 60 ] || ! kill -0 "$pid" 2> /dev/null; then
            echo "OSMates showed no library window; its windows: ${windows:-none}" >&2
            kill "$pid" 2> /dev/null
            cat "$log"
            exit 1
        fi
        sleep 1
        tries=$((tries + 1))
        windows=$(osascript -e "tell application \"System Events\" to get value of attribute \"AXIdentifier\" of \
every window of (first process whose unix id is $pid)" 2> /dev/null)
    done
    sleep 5
    if ! kill -0 "$pid" 2> /dev/null; then
        echo "OSMates quit after it opened its library window" >&2
        cat "$log"
        exit 1
    fi
    echo "OSMates opened its library window after $tries s; its windows: $windows"
    kill "$pid"
    ;;
*)
    echo "usage: $0 pack | test | launch <OSMates.app>" >&2
    exit 64
    ;;
esac
