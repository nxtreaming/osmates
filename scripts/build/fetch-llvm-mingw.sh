#!/bin/sh
# Fetches llvm-mingw, the toolchain that links the guest agent for Windows on Arm (ADR-0028).
# Usage: scripts/build/fetch-llvm-mingw.sh <folder>
set -eu
VERSION=20260922
# The digest GitHub lists for the release asset.
SHA256=52e5f5a7b131021d0c39a37a38fa380a1da7885cd04bd61afd0cd4ecfb8bc1f3
output=$1
[ "$(cat "$output/.version" 2>/dev/null)" = "$VERSION" ] && exit 0
archive="$output.download/llvm-mingw-$VERSION-ucrt-macos-universal.tar.xz"
mkdir -p "$output.download"
if ! echo "$SHA256  $archive" | shasum -a 256 -c -s 2>/dev/null; then
    curl --fail --silent --show-error --location --output "$archive" \
        "https://github.com/mstorsjo/llvm-mingw/releases/download/$VERSION/$(basename "$archive")"
    echo "$SHA256  $archive" | shasum -a 256 -c -s
fi
rm -rf "$output"
mkdir -p "$output"
tar -xJf "$archive" -C "$output" --strip-components 1
echo "$VERSION" >"$output/.version"
