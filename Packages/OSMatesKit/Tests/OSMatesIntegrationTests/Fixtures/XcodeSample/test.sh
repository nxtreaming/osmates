#!/bin/sh
# Usage: test.sh <result bundle>. Runs the sample's UI test on the first available iPhone simulator.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
project="$here/XcodeSample.xcodeproj"
device=$(/usr/bin/xcrun simctl list devices available |
    /usr/bin/sed -n 's/^ *iPhone[^(]*(\([0-9A-F-]\{36\}\)).*/\1/p' | /usr/bin/head -n 1)
[ -n "$device" ] || { echo "no available iPhone simulator" >&2; exit 69; }
/bin/rm -rf "$1"
exec /usr/bin/xcodebuild test -project "$project" -scheme XcodeSample -destination "id=$device" \
    -resultBundlePath "$1"
