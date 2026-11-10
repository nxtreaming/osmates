#!/bin/sh
# Fetches what the integration suites run in their guests, each checked by its SHA-256:
# - fio: fio 3.43 for Windows, which measures the disk (ADR-0046). GPLv2.
# - windows-update: a pinned cumulative update for the suite's ISO build, which servicing-stop installs and stops the
#   machine over (ADR-0060). 4.5 GB, from the Microsoft Update Catalog.
# - alsa: alsa-utils and the libraries the Ubuntu 26.04 cloud image lacks, from resolute's release pocket, which
#   IntegrationTests.HypervisorEngine installs from its seed disc to play and record (ADR-0099). About 3.8 MB.
# - webview2: Microsoft's WebView2 SDK 1.0.4314.35 from nuget.org, whose WPF control, Core and Arm64 loader the Windows
#   suite's graphics step loads in Windows PowerShell (ADR-0114). 9.4 MB.
# - edk2: Debian trixie's release build of EDK2, 2025.02-8, from snapshot.debian.org by its SHA-1 there, whose
#   Secure Boot code the Windows suite's firmware-update step puts in a machine before it updates it (ADR-0172). 5 MB.
# - bench: fio 3.43 (GPLv2) and iperf3 3.22 (BSD-3-Clause) for macOS on Apple silicon, built from their release
#   tarballs: the benchmark runs them in a macOS guest, and iperf3 as the Mac's server (ADR-0171).
# Downloaded for the tests only, never committed or put in the app.
# Usage: scripts/test/fetch-test-tools.sh <folder> fio|windows-update|alsa|webview2|edk2|bench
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
alsa)
    pool=http://ports.ubuntu.com/ubuntu-ports/pool/main
    fetch "$pool/a/alsa-utils/alsa-utils_1.2.15.2-1ubuntu1_arm64.deb" "$output/alsa/alsa-utils_1.2.15.2-1ubuntu1_arm64.deb" \
        fdfbf3189392e35820d8d9e3c694f6b15f9fac4de0e8737fe2db95c902c7239e
    fetch "$pool/a/alsa-lib/libasound2-data_1.2.15.3-1ubuntu1_all.deb" "$output/alsa/libasound2-data_1.2.15.3-1ubuntu1_all.deb" \
        58de2389bf26156f357530db74065ca4b39e15497b956b7610f3030c1fd769b9
    fetch "$pool/a/alsa-lib/libasound2t64_1.2.15.3-1ubuntu1_arm64.deb" "$output/alsa/libasound2t64_1.2.15.3-1ubuntu1_arm64.deb" \
        d63988a3869ab50caad49a2cfbd7173f0d8c7851bc70d5c22b21e571146c795e
    fetch "$pool/a/alsa-lib/libatopology2t64_1.2.15.3-1ubuntu1_arm64.deb" \
        "$output/alsa/libatopology2t64_1.2.15.3-1ubuntu1_arm64.deb" \
        03c7cee04e0a0e3fa158ca2bd333063fa82c920eefa1d0700958980b9908fd98
    fetch "$pool/f/fftw3/libfftw3-single3_3.3.10-2fakesync1build3_arm64.deb" \
        "$output/alsa/libfftw3-single3_3.3.10-2fakesync1build3_arm64.deb" \
        639dda3f8a6fd35806dd7c50bc03603dc1c38cce5cda0fd2b6d21f89e086bb99
    fetch "$pool/g/gcc-16/libgomp1_16-20260322-1ubuntu1_arm64.deb" "$output/alsa/libgomp1_16-20260322-1ubuntu1_arm64.deb" \
        a9d1fc09eebccb7049b408ef51362ad6c44d0421570d47410af072b52d14481e
    fetch "$pool/libs/libsamplerate/libsamplerate0_0.2.2-4build2_arm64.deb" \
        "$output/alsa/libsamplerate0_0.2.2-4build2_arm64.deb" \
        17484c4dde6fbd56c05dd902fecfd2ecdb8182f0da07cee37d8fbec926bcdfe4
    touch "$output/alsa/fetched"
    ;;
webview2)
    package="$output/webview2/microsoft.web.webview2.1.0.4314.35.nupkg"
    fetch https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/1.0.4314.35/microsoft.web.webview2.1.0.4314.35.nupkg \
        "$package" 90778deb1b77e36292828b4b5833c9255c27533f40e0ddd55891ae718944edc4
    unzip -o -j -q "$package" lib/net462/Microsoft.Web.WebView2.Core.dll lib/net462/Microsoft.Web.WebView2.Wpf.dll \
        runtimes/win-arm64/native/WebView2Loader.dll -d "$output/webview2/sdk"
    touch "$output/webview2/fetched"
    ;;
edk2)
    folder="$output/edk2-2025.02-8"
    package="$folder/qemu-efi-aarch64_2025.02-8_all.deb"
    fetch https://snapshot.debian.org/file/8b0f6d49c60251dce4dc436a6a0e544915653cef "$package" \
        4f2fd058b799145b8bba4b7297cb6b5b3ff1ab528b49b3c82eb287f8de56401f
    bsdtar -xOf "$package" data.tar.xz | bsdtar -xOf - ./usr/share/AAVMF/AAVMF_CODE.secboot.fd > "$folder/code.fd.download"
    echo "91fc9c886d9a2f7c358d13f3d93f14b360ce8192f92fc1e8f5adf9de25edd98d  $folder/code.fd.download" | shasum -a 256 -c -s
    mv "$folder/code.fd.download" "$folder/code.fd"
    echo 2025.02-8 > "$folder/version.txt"
    touch "$folder/fetched"
    ;;
bench)
    sources="$output/bench/sources"
    fetch https://brick.kernel.dk/snaps/fio-3.43.tar.gz "$sources/fio-3.43.tar.gz" \
        6f57893c7a73d9ed72e9e2b6e15f136a99c137bd6a7645fdeeb4a40b3e9da78d
    fetch https://downloads.es.net/pub/iperf/iperf-3.22.tar.gz "$sources/iperf-3.22.tar.gz" \
        1c0d0fb02c52626111d6e132db80edfbf27bbaff8bd9245df2a371dcb0b35a92
    build="$output/bench/build"
    rm -rf "$build"
    mkdir -p "$build" "$output/bench/macos"
    tar -xzf "$sources/fio-3.43.tar.gz" -C "$build"
    tar -xzf "$sources/iperf-3.22.tar.gz" -C "$build"
    # Without Homebrew on the path, the tools link only macOS's own libraries and run in a guest.
    clean() { env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$HOME" MACOSX_DEPLOYMENT_TARGET=14.0 "$@"; }
    (cd "$build/iperf-3.22" && clean ./configure --without-openssl --without-sctp --disable-shared >/dev/null &&
        clean make -j4 >/dev/null)
    (cd "$build/fio-3.43" && clean ./configure --disable-native --disable-lex --disable-http --disable-libnfs \
        --disable-tcmalloc >/dev/null && clean make -j4 >/dev/null)
    install -m 0755 "$build/fio-3.43/fio" "$output/bench/macos/fio"
    install -m 0755 "$build/iperf-3.22/src/iperf3" "$output/bench/macos/iperf3"
    rm -rf "$build"
    ;;
*)
    echo "usage: $0 <folder> fio|windows-update|alsa|webview2|edk2|bench" >&2
    exit 2
    ;;
esac
