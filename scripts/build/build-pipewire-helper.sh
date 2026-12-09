#!/usr/bin/env bash
set -euo pipefail

# Usage: build-pipewire-helper.sh <folder>
# Writes <folder>/osmates-agent-pipewire, the PipeWire end of a Wayland screen's capture, which the Linux agent carries
# (ADR-0246). llvm-mingw's clang and lld build it against a sysroot of Debian trixie's arm64 packages, which
# ThirdParty/glibc and ThirdParty/pipewire pin, and the kernel's headers that glibc's include, which put no code into
# it. Only glibc's start files are linked in: the C library and libpipewire are the guest's, found at run time. A build
# of the same inputs is skipped.

if [[ $# -ne 1 ]]; then
    echo "usage: $0 <folder>" >&2
    exit 64
fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
mkdir -p "$1"
OUTPUT="$(cd "$1" && pwd)/osmates-agent-pipewire"
SOURCE="$ROOT/osmates-agent/linux/pipewire/osmates-agent-pipewire.c"
SYSROOT="$ROOT/.build/linux-sysroot"
DOWNLOADS="$ROOT/.build/linux-sysroot.download"
KERNEL_HEADERS_URL="https://snapshot.debian.org/file/70a24f2faafa6d008249156b7ec085e6a5740c49"
KERNEL_HEADERS_SHA256="8b4848725a2705e5b1612f2135c44300716690ba762368ab87df127e9a5ed416"

"$ROOT/scripts/build/fetch-llvm-mingw.sh" "$ROOT/.build/llvm-mingw"
LLVM="$ROOT/.build/llvm-mingw/bin"

manifest() {
    plutil -extract "$2" raw -o - "$ROOT/ThirdParty/$1/component.json"
}
# deb <url> <sha256>: the package, downloaded once and kept while its SHA-256 holds; prints its path.
deb() {
    local file="$DOWNLOADS/$2.deb"
    if ! echo "$2  $file" | shasum -a 256 -c -s 2>/dev/null; then
        mkdir -p "$DOWNLOADS"
        curl --fail --silent --show-error --location --output "$file.download" "$1"
        if ! echo "$2  $file.download" | shasum -a 256 -c -s; then
            echo "error: $1 does not have the SHA-256 its pin names" >&2
            rm -f "$file.download"
            exit 1
        fi
        mv "$file.download" "$file"
    fi
    printf '%s\n' "$file"
}
PACKAGES=()
for id in glibc pipewire; do
    PACKAGES+=("$(deb "$(manifest "$id" source.url)" "$(manifest "$id" source.sha256)")")
    for ((index = 0; index < $(manifest "$id" packages); index++)); do
        PACKAGES+=("$(deb "$(manifest "$id" "packages.$index.url")" "$(manifest "$id" "packages.$index.sha256")")")
    done
done
PACKAGES+=("$(deb "$KERNEL_HEADERS_URL" "$KERNEL_HEADERS_SHA256")")

PACKAGE_DIGESTS="$(printf '%s\n' "${PACKAGES[@]}" | xargs -n 1 basename | sort | tr '\n' ' ')"
if [[ "$(cat "$SYSROOT/.packages" 2>/dev/null)" != "$PACKAGE_DIGESTS" ]]; then
    rm -rf "$SYSROOT" "$SYSROOT.unpack"
    mkdir -p "$SYSROOT" "$SYSROOT.unpack"
    for package in "${PACKAGES[@]}"; do
        rm -rf "$SYSROOT.unpack"/*
        tar -xf "$package" -C "$SYSROOT.unpack"
        tar -xf "$SYSROOT.unpack"/data.tar.* -C "$SYSROOT"
    done
    rm -rf "$SYSROOT.unpack"
    # libc.so's linker script names /lib, which trixie merged into /usr/lib.
    ln -sfn usr/lib "$SYSROOT/lib"
    printf '%s' "$PACKAGE_DIGESTS" > "$SYSROOT/.packages"
fi

LIB="$SYSROOT/usr/lib/aarch64-linux-gnu"
# No GCC start files or libgcc: glibc's own start files and the C library are all it links, and outline atomics,
# which would call libgcc, are off.
FLAGS=(
    --target=aarch64-linux-gnu --sysroot="$SYSROOT" -fuse-ld=lld
    -isystem "$SYSROOT/usr/include/pipewire-0.3" -isystem "$SYSROOT/usr/include/spa-0.2"
    -std=gnu11 -O2 -Wall -Wextra -Werror -Wno-missing-field-initializers
    -mno-outline-atomics -fstack-protector-strong -D_FORTIFY_SOURCE=2
    -nostartfiles -nodefaultlibs
    -Wl,--as-needed,-z,relro,-z,now,--build-id=none -s
)
INPUTS="$(cat "$SYSROOT/.packages" "$ROOT/.build/llvm-mingw/.version" "$SOURCE"; printf '%s\n' "${FLAGS[@]}")"
STAMP="$(printf '%s' "$INPUTS" | shasum -a 256 | cut -d ' ' -f 1)"
if [[ -f "$OUTPUT" && "$(cat "$OUTPUT.inputs" 2>/dev/null)" == "$STAMP" ]]; then
    exit 0
fi
"$LLVM/clang" "${FLAGS[@]}" "$LIB/Scrt1.o" "$LIB/crti.o" "$SOURCE" -lpipewire-0.3 -lc "$LIB/crtn.o" -o "$OUTPUT.new"
# The guest's glibc must be at least 2.34, the newest version any symbol it takes was added in.
NEWEST="$("$LLVM/llvm-nm" -D -u "$OUTPUT.new" | grep -o 'GLIBC_[0-9.]*' | sort -uV | tail -1)"
if [[ "$NEWEST" != "GLIBC_2.34" ]]; then
    echo "error: osmates-agent-pipewire needs $NEWEST, past the glibc 2.34 its guests are held to" >&2
    rm -f "$OUTPUT.new"
    exit 1
fi
mv "$OUTPUT.new" "$OUTPUT"
printf '%s' "$STAMP" > "$OUTPUT.inputs"
