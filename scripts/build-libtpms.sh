#!/bin/sh
# Builds libtpms and OpenSSL's libcrypto, static, into the XCFramework OSMatesTPM links (ADR-0022).
# Needs autoconf, automake and libtool. Usage: scripts/build-libtpms.sh <path of the .xcframework>
set -eu

OPENSSL_VERSION=3.5.9
# Its OpenPGP signature by OpenSSL, C46E D3F2 CBEF DA1F DAAD A442 64ED 7B1D CCE7 1CB2, was checked.
OPENSSL_SHA256=603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a
LIBTPMS_VERSION=0.10.2
# Its OpenPGP signature by Stefan Berger, B818 B9CA DF90 89C2 D5CE C66B 75AD 6580 2A0B 4211, was checked.
LIBTPMS_SHA256=edac03680f8a4a1c5c1d609a10e3f41e1a129e38ff5158f0c8deaedc719fb127
DEPLOYMENT_TARGET=27.0

output=$1
root=$(cd "$(dirname "$0")/.." && pwd)
work="$root/.build/libtpms"
jobs=$(sysctl -n hw.ncpu)
export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"

fetch() {
    mkdir -p "$work/downloads"
    if ! echo "$3  $work/downloads/$2" | shasum -a 256 -c -s 2>/dev/null; then
        curl --fail --silent --show-error --location "$1" --output "$work/downloads/$2"
        echo "$3  $work/downloads/$2" | shasum -a 256 -c -s
    fi
}

fetch "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz" \
    "openssl-$OPENSSL_VERSION.tar.gz" "$OPENSSL_SHA256"
fetch "https://github.com/stefanberger/libtpms/archive/refs/tags/v$LIBTPMS_VERSION.tar.gz" \
    "libtpms-$LIBTPMS_VERSION.tar.gz" "$LIBTPMS_SHA256"

rm -rf "$work/source" "$work/prefix" "$work/headers"
mkdir -p "$work/source/openssl" "$work/source/libtpms" "$work/prefix" "$work/headers/libtpms"
tar -xzf "$work/downloads/openssl-$OPENSSL_VERSION.tar.gz" -C "$work/source/openssl" --strip-components 1
tar -xzf "$work/downloads/libtpms-$LIBTPMS_VERSION.tar.gz" -C "$work/source/libtpms" --strip-components 1

(
    cd "$work/source/openssl"
    ./Configure darwin64-arm64-cc no-shared no-module no-tests no-docs no-apps \
        --prefix="$work/prefix" --libdir=lib >/dev/null
    make -j "$jobs" build_libs >/dev/null
    make install_dev >/dev/null 2>&1
)

(
    cd "$work/source/libtpms"
    ./autogen.sh --with-openssl --with-tpm2 --without-tpm1 --disable-shared --enable-static \
        --prefix="$work/prefix" CPPFLAGS="-I$work/prefix/include" LDFLAGS="-L$work/prefix/lib" \
        CFLAGS="-O2 -fno-common" >/dev/null 2>&1
    make -j "$jobs" >/dev/null
    make install >/dev/null
)

libtool -static -no_warning_for_no_symbols -o "$work/libtpms-crypto.a" "$work/prefix/lib/libtpms.a" \
    "$work/prefix/lib/libcrypto.a"
cp "$work/prefix/include/libtpms/"*.h "$work/headers/libtpms/"
cat >"$work/headers/module.modulemap" <<'EOF'
module CLibTPMS {
    header "libtpms/tpm_library.h"
    header "libtpms/tpm_error.h"
    header "libtpms/tpm_memory.h"
    header "libtpms/tpm_nvfilename.h"
    export *
}
EOF

rm -rf "$output"
xcodebuild -create-xcframework -library "$work/libtpms-crypto.a" -headers "$work/headers" -output "$output" >/dev/null
