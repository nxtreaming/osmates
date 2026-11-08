#!/usr/bin/env bash
set -euo pipefail

# Usage: make-graphics-probes.sh <output folder>
# Builds the Windows programs and copies the scripts IntegrationTests.Windows' graphics step runs (ADR-0114).

if [[ $# -ne 1 ]]; then
    echo "usage: $0 <output folder>" >&2
    exit 64
fi
output="$1"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source="$here/graphics-probe"
mingw="$here/../../.build/llvm-mingw"

"$here/../build/fetch-llvm-mingw.sh" "$mingw"
export PATH="$mingw/bin:$PATH"

mkdir -p "$output"
aarch64-w64-mingw32-clang -O2 -o "$output/graphics-probe.exe" "$source/graphics-probe.c" \
    -ld3d9 -ld3d11 -ld3d12 -ldxgi -ldxguid -luser32 -lgdi32
aarch64-w64-mingw32-clang -O2 -o "$output/gl-probe-arm64.exe" "$source/gl-probe.c" -lopengl32 -lpsapi -lgdi32
x86_64-w64-mingw32-clang -O2 -o "$output/gl-probe-x64.exe" "$source/gl-probe.c" -lopengl32 -lpsapi -lgdi32
install -m 0644 "$source/probe.html" "$source/cdp.ps1" "$source/webview2-wpf.ps1" "$source/edge-gpu.ps1" "$output/"
