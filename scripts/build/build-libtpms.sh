#!/bin/sh
# Builds libtpms and OpenSSL's libcrypto, static, into the XCFramework OSMatesTPM links (ADR-0022).
# Needs autoconf, automake and libtool. Usage: scripts/build/build-libtpms.sh <path of the .xcframework>
set -eu

DEPLOYMENT_TARGET=27.0

output=$1
root=$(cd "$(dirname "$0")/../.." && pwd)

# Each version, URL and SHA-256 is in the component's manifest, ThirdParty/<id>/component.json (ADR-0087).
manifest() {
    plutil -extract "$2" raw -o - "$root/ThirdParty/$1/component.json"
}
OPENSSL_VERSION=$(manifest openssl version)
OPENSSL_URL=$(manifest openssl source.url)
OPENSSL_SHA256=$(manifest openssl source.sha256)
LIBTPMS_VERSION=$(manifest libtpms version)
LIBTPMS_URL=$(manifest libtpms source.url)
LIBTPMS_SHA256=$(manifest libtpms source.sha256)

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

fetch "$OPENSSL_URL" "openssl-$OPENSSL_VERSION.tar.gz" "$OPENSSL_SHA256"
fetch "$LIBTPMS_URL" "libtpms-$LIBTPMS_VERSION.tar.gz" "$LIBTPMS_SHA256"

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
