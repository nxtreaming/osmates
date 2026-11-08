#!/usr/bin/env bash
set -euo pipefail

# Usage: make-arch-probes.sh <output folder>
# Builds the Windows programs IntegrationTests.Windows runs to check the architecture choice (ADR-0041).

if [[ $# -ne 1 ]]; then
    echo "usage: $0 <output folder>" >&2
    exit 64
fi
output="$1"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source="$here/arch-probe"
mingw="$here/../../.build/llvm-mingw"

"$here/../build/fetch-llvm-mingw.sh" "$mingw"
export PATH="$mingw/bin:$PATH"

mkdir -p "$output"
aarch64-w64-mingw32-clang -marm64x -O2 -o "$output/arch-probe-arm64x.exe" "$source/arch-probe.c"
x86_64-w64-mingw32-clang -O2 -o "$output/arch-probe-x64.exe" "$source/arch-probe.c"
# windres reads the manifest beside admin.rc, so build the resource from that folder.
aarch64-w64-mingw32-windres -I "$source" "$source/admin.rc" "$output/admin.res.o"
aarch64-w64-mingw32-clang -marm64x -O2 -o "$output/arch-probe-admin.exe" "$source/arch-probe.c" "$output/admin.res.o"
rm -f "$output/admin.res.o"
