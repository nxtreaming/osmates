#!/bin/sh
# build.sh [output folder]: builds video-decode and vz-config, ad hoc signed.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
out=${1:-$repo/.build/video-decode-probe}
mkdir -p "$out"
swiftc -O -swift-version 5 -module-name VideoDecode -o "$out/video-decode" \
    "$here/main.swift" "$here/Streams.swift" "$here/Decode.swift"
codesign --force --timestamp=none --sign - "$out/video-decode"
swiftc -O -swift-version 5 -module-name VZConfig -o "$out/vz-config" "$here/vz-config.swift"
codesign --force --timestamp=none --sign - --entitlements "$here/vz-config.entitlements" "$out/vz-config"
echo "built $out/video-decode $out/vz-config"
