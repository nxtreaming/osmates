#!/bin/sh
# Fetches what the Windows integration suite runs in its guest, each checked by its SHA-256:
# - fio: fio 3.43 for Windows, which measures the disk (ADR-0046). GPLv2.
# - windows-update: a pinned cumulative update for the suite's ISO build, which servicing-stop installs and stops the
#   machine over (ADR-0060). 4.5 GB, from the Microsoft Update Catalog.
# Downloaded for the tests only, never committed or put in the app.
# Usage: scripts/fetch-test-tools.sh <folder> fio|windows-update
set -eu
output=$1
tool=$2

# fetch <url> <file> <sha256>
fetch() {
    echo "$3  $2" | shasum -a 256 -c -s 2>/dev/null && return 0
    mkdir -p "$(dirname "$2")"
    curl --fail --silent --show-error --location --output "$2.download" "$1"
    echo "$3  $2.download" | shasum -a 256 -c -s
    mv "$2.download" "$2"
}

case "$tool" in
fio)
    fetch "https://github.com/axboe/fio/releases/download/fio-3.43/fio-3.43-x64.msi" "$output/fio-3.43-x64.msi" \
        8299e6e6fbc024d3b74aa1ce62fb94ef6960b45629fbfa678b720834b6eb34aa
    ;;
windows-update)
    # 2026-10 Cumulative Update for Windows 11, version 26H2 for arm64-based Systems (KB5127648) (26300.9711), for
    # win11-26300.iso. The catalog lists its checkpoint, KB5043080, too, which that build has already: with both in one
    # folder DISM staged the update and ended with 0x80070228, and alone the update ends with 3010.
    folder="$output/windows-update/KB5127648"
    files=https://catalog.sf.dl.delivery.mp.microsoft.com/filestreamingservice/files
    fetch "$files/037a7452-6152-4e16-a6bc-e495dbb16e50/public/windows11.0-kb5127648-arm64_630ff4173d7728e4123461cba51b63a6ec53df40.msu" \
        "$folder/windows11.0-kb5127648-arm64_630ff4173d7728e4123461cba51b63a6ec53df40.msu" \
        964fb595dc32c4cd4ed5819e15e87be80e1145ae20cf54e10a08a440cc90b9e5
    # The build the update brings, which the step checks the guest's against.
    echo 26300.9711 > "$folder/build.txt"
    ;;
*)
    echo "usage: $0 <folder> fio|windows-update" >&2
    exit 2
    ;;
esac
