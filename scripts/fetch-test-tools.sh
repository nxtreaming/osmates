#!/bin/sh
# Fetches fio 3.43 for Windows, which the Windows integration suite runs in its guest to measure the disk (ADR-0046).
# fio is GPLv2: it is downloaded for the tests and never committed or put in the app.
# Usage: scripts/fetch-test-tools.sh <folder>
set -eu
VERSION=3.43
# The digest GitHub lists for the release asset.
SHA256=8299e6e6fbc024d3b74aa1ce62fb94ef6960b45629fbfa678b720834b6eb34aa
output=$1
installer="$output/fio-$VERSION-x64.msi"
echo "$SHA256  $installer" | shasum -a 256 -c -s 2>/dev/null && exit 0
mkdir -p "$output"
curl --fail --silent --show-error --location --output "$installer.download" \
    "https://github.com/axboe/fio/releases/download/fio-$VERSION/fio-$VERSION-x64.msi"
echo "$SHA256  $installer.download" | shasum -a 256 -c -s
mv "$installer.download" "$installer"
