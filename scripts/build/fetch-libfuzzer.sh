#!/bin/sh
# Builds libFuzzer with Xcode's clang from the LLVM sources libfuzzer-sys carries, for make fuzz (ADR-0103), which
# runs it again when the library is missing or older than this script. A dynamic library, so the test bundle and
# libOSMatesCore.dylib share one libFuzzer and its coverage (ADR-0220).
# Usage: scripts/build/fetch-libfuzzer.sh <folder>
set -eu
# The agent's fuzz crate pins the same libfuzzer-sys version.
VERSION=0.4.13
# The checksum crates.io lists for the crate.
SHA256=a9fd2f41a1cba099f79a0b6b6c35656cf7c03351a7bae8ff0f28f25270f929d2
output=$1
archive="$output.download/libfuzzer-sys-$VERSION.crate"
mkdir -p "$output.download"
if ! echo "$SHA256  $archive" | shasum -a 256 -c -s 2>/dev/null; then
    curl --fail --silent --show-error --location --output "$archive" \
        "https://crates.io/api/v1/crates/libfuzzer-sys/$VERSION/download"
    echo "$SHA256  $archive" | shasum -a 256 -c -s
fi
rm -rf "$output"
mkdir -p "$output/objects"
tar -xzf "$archive" -C "$output" --strip-components 1 "libfuzzer-sys-$VERSION/libfuzzer"
for source in "$output"/libfuzzer/Fuzzer*.cpp; do
    [ "$(basename "$source")" = FuzzerMain.cpp ] && continue
    xcrun clang++ -std=c++17 -O2 -g -c "$source" -o "$output/objects/$(basename "$source" .cpp).o"
done
xcrun clang++ -dynamiclib -install_name @rpath/libFuzzer.dylib -o "$output/libFuzzer.dylib" "$output"/objects/*.o
