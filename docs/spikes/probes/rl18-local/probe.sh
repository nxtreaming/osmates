#!/bin/sh
# Builds helper-probe into <work dir>, signs a plain and a sandboxed copy ad hoc, and runs README.md's checks.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
work=${1:?usage: probe.sh <work dir>}
mkdir -p "$work"
swiftc -O -o "$work/helper-probe" "$here/helper-probe.swift" \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$here/Info.plist"
codesign -s - -f "$work/helper-probe"
cp "$work/helper-probe" "$work/helper-probe-sandboxed"
codesign -s - -f --entitlements "$here/exception.entitlements" "$work/helper-probe-sandboxed"

# The test name the sandbox refuses, the one the exception names, and com.apple.cloudd, which it does not.
"$work/helper-probe" lookup com.apple.ScreenTimeAgent com.apple.cloudd
"$work/helper-probe-sandboxed" lookup com.apple.ScreenTimeAgent com.apple.cloudd
# The same sandbox without the exception.
cp "$work/helper-probe" "$work/helper-probe-control"
cp "$here/exception.entitlements" "$work/control.entitlements"
/usr/libexec/PlistBuddy -c 'Delete :com.apple.security.temporary-exception.mach-lookup.global-name' \
    "$work/control.entitlements" >/dev/null
codesign -s - -f --entitlements "$work/control.entitlements" "$work/helper-probe-control"
"$work/helper-probe-control" lookup com.apple.ScreenTimeAgent com.apple.cloudd

# 127.0.0.1 on a port the system picks, and one request from curl.
"$work/helper-probe-sandboxed" listen 0 > "$work/listen.log" 2>&1 &
for _ in 1 2 3 4 5 6 7 8 9 10; do grep -q listening "$work/listen.log" && break; sleep 0.3; done
port=$(sed -n 's/listening: 127.0.0.1://p' "$work/listen.log")
curl -s -m 5 "http://127.0.0.1:$port/mcp"
wait
cat "$work/listen.log"

# The build the helper reads: its own app, from where a development build lives, and an app under /Applications.
rm -rf "$work/Probe.app"
mkdir -p "$work/Probe.app/Contents/Helpers" "$work/Probe.app/Contents/MacOS"
cp /System/Applications/Calculator.app/Contents/Info.plist "$work/Probe.app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string com.osmates.probe.App "$work/Probe.app/Contents/Info.plist"
plutil -replace CFBundleExecutable -string Probe "$work/Probe.app/Contents/Info.plist"
cp "$work/helper-probe" "$work/Probe.app/Contents/MacOS/Probe"
cp "$work/helper-probe-sandboxed" "$work/Probe.app/Contents/Helpers/helper-probe"
codesign -s - -f --entitlements "$here/exception.entitlements" "$work/Probe.app/Contents/Helpers/helper-probe"
codesign -s - -f "$work/Probe.app"
"$work/helper-probe" signature "$work/Probe.app"
"$work/Probe.app/Contents/Helpers/helper-probe" signature "$work/Probe.app" || true
"$work/Probe.app/Contents/Helpers/helper-probe" signature /System/Applications/Calculator.app
