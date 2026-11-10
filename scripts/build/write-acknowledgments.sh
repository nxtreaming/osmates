#!/bin/sh
# The app's SPDX document and notices, held to the license policy, after the guest agent's phase (ADR-0087).
# Usage: scripts/build/write-acknowledgments.sh <resources folder> <osmates-sbom>
set -eu

if [ $# -ne 2 ]; then
    echo "usage: $0 <resources folder> <osmates-sbom>" >&2
    exit 64
fi
resources=$1
tool=$2
root=$(cd "$(dirname "$0")/../.." && pwd)
work="${DERIVED_FILE_DIR:-$root/.build/acknowledgments}/acknowledgments"
mkdir -p "$work"

# Xcode runs build phases with a PATH that lacks rustup's.
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"

# rustup picks the pinned toolchain from the working directory; the agent's phase fetched the crates and llvm-mingw.
cd "$root/osmates-agent"
for system in linux:aarch64-unknown-linux-musl macOS:aarch64-apple-darwin windows:aarch64-pc-windows-gnullvm; do
    cargo metadata --format-version 1 --locked --offline --filter-platform "${system#*:}" >"$work/${system%%:*}.json"
done
/usr/bin/textutil -convert txt -stdout "$(rustc --print sysroot)/share/doc/rust/COPYRIGHT-library.html" \
    >"$work/COPYRIGHT-library.txt"
rust=$(rustc -vV | sed -n 's/^release: //p')
rust_llvm=$(rustc -vV | sed -n 's/^LLVM version: //p')
mingw_llvm=$("$root/.build/llvm-mingw/bin/clang" --version | sed -n 's/^clang version \([0-9.]*\).*/\1/p')
# A pipeline's status is sed's, so a banner that changed gives an empty version, not an error.
for found in "Rust:$rust" "Rust's LLVM:$rust_llvm" "llvm-mingw's LLVM:$mingw_llvm"; do
    case ${found#*:} in
    [0-9]*.[0-9]*.[0-9]*) ;;
    *)
        echo "error: no version of ${found%%:*} in its toolchain's output" >&2
        exit 1
        ;;
    esac
done
commit=$(git -C "$root" rev-parse HEAD 2>/dev/null || true)
# The official app carries the private package, which Packages/OSMatesEdition's manifest adds on the same condition,
# under its license agreement; release.sh checks the document against osmatesd (ADR-0164).
agreement=
if [ -f "$root/Packages/OSMatesEdition/Pro/Package.swift" ]; then
    agreement="$root/docs/legal/eula.md"
fi

"$tool" bundle --repository "$root" --resources "$resources" \
    --cargo "linux=$work/linux.json" --cargo "macOS=$work/macOS.json" --cargo "windows=$work/windows.json" \
    --rust-notices "$work/COPYRIGHT-library.txt" --rust "$rust" --rust-llvm "$rust_llvm" \
    --llvm-mingw-llvm "$mingw_llvm" --version "${MARKETING_VERSION:?}" ${commit:+--commit "$commit"} \
    ${agreement:+--agreement "$agreement"}
