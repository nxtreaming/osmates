#!/bin/sh
# Builds the SF-05 probe into <out dir>: sf05 and serve, signed with the Apple Development identity as a Debug worker
# is, and SF05 Probe.app and SF05 Probe B.app (P2, P3), apps of their own as the worker is (LSUIElement, no Local
# Network usage string), launched with open. Run under the host's build lock.
set -e
here=$(cd "$(dirname "$0")" && pwd)
out=$1
identity=${SF05_IDENTITY:-Apple Development}
mkdir -p "$out"
xcrun swiftc -O -swift-version 5 "$here/sf05.swift" -o "$out/sf05"
xcrun swiftc -O -swift-version 5 "$here/serve.swift" -o "$out/serve"
codesign -f -s "$identity" --entitlements "$here/ent.plist" "$out/sf05"
codesign -f -s "$identity" "$out/serve"
for variant in "SF05 Probe:com.osmates.probe.sf05" "SF05 Probe B:com.osmates.probe.sf05b"; do
  name=${variant%%:*}
  id=${variant#*:}
  app="$out/$name.app"
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS"
  cp "$out/sf05" "$app/Contents/MacOS/sf05"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>sf05</string>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>27.0</string>
<key>LSUIElement</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
  codesign -f -s "$identity" --entitlements "$here/ent.plist" "$app"
done
codesign -dvv "$out/SF05 Probe.app" 2>&1 | grep -E "Identifier|Authority|TeamIdentifier"
