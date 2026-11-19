#!/bin/sh
# build.sh [identity] [output folder]: ad hoc by default, which registering the daemon cannot use.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
identity=${1:--}
out=${2:-$repo/.build/bridged-probe}
app=$out/BridgedProbe.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Library/LaunchDaemons"
swiftc -O -module-name BridgedHelper -o "$app/Contents/Helpers/bridged-helper" "$here/Shared.swift" "$here/helper/main.swift"
swiftc -O -module-name BridgedProbe -o "$app/Contents/MacOS/bridged-probe" "$here/Shared.swift" "$here/probe/main.swift"
cp "$here/Info.plist" "$app/Contents/Info.plist"
cp "$here/com.osmates.probe.bridged.helper.plist" "$app/Contents/Library/LaunchDaemons/"
codesign --force --options runtime --timestamp=none --sign "$identity" --identifier com.osmates.probe.bridged.helper \
    "$app/Contents/Helpers/bridged-helper"
codesign --force --options runtime --timestamp=none --sign "$identity" --entitlements "$here/probe.entitlements" "$app"
codesign --verify --strict "$app/Contents/Helpers/bridged-helper"
codesign --verify --strict "$app"
for code in "$app/Contents/Helpers/bridged-helper" "$app"; do
    codesign -dv "$code" 2>&1 | grep -E '^(Identifier|TeamIdentifier|Authority)=' | head -3
done
echo "built $app"
