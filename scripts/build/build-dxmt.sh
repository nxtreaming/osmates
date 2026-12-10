#!/bin/sh
# Builds DXMT, Direct3D 11 and 12 on Metal, as libdxmt-native.xcframework: the dynamic library, signed ad hoc, that a
# Direct3D context's process of the render server opens by name. It links LLVM 15's libraries, which the script builds
# from source first and keeps for the next build.
# Needs meson, ninja, cmake and Xcode's Metal Toolchain.
# Usage: scripts/build/build-dxmt.sh <path of libdxmt-native.xcframework>
set -eu

DEPLOYMENT_TARGET=26.4
# The DirectX headers DXMT compiles against, the commit its fork's include/native/directx submodule names. They declare
# types and interfaces and put no code of their own into the library.
DIRECTX_HEADERS_REVISION=9df86f2341616ef1888ae59919feaa6d4fad693d
DIRECTX_HEADERS_SHA256=9c1b8bbfd2d6c758fac4d93c2808a46bc1eee429fe656b4f21b29e02615aa8aa

[ $# -eq 1 ] || { echo "usage: $0 <path of libdxmt-native.xcframework>" >&2; exit 64; }
output=$1
frameworks=$(dirname "$output")
root=$(cd "$(dirname "$0")/../.." && pwd)
work="$root/.build/dxmt"
stage="$work/package"
export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
export TMPDIR="$work/tmp"

step() {
    echo "build-dxmt: $*"
}

fail() {
    echo "build-dxmt: error: $*" >&2
    exit 1
}

need() {
    command -v "$1" >/dev/null 2>&1 || fail "$1 is missing; $2"
}

cleanup() {
    rm -rf "$stage" "$TMPDIR"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$TMPDIR"

[ "$(uname -m)" = arm64 ] || fail "this builds for macOS on Apple silicon"
need meson "brew install meson"
need ninja "brew install ninja"
need cmake "brew install cmake"
xcrun metal --version >/dev/null 2>&1 ||
    fail "Xcode's Metal Toolchain is missing, which DXMT's shaders need; xcodebuild -downloadComponent MetalToolchain"

# Each revision, URL and SHA-256 is in the component's manifest, ThirdParty/<id>/component.json (ADR-0087).
manifest() {
    plutil -extract "$2" raw -o - "$root/ThirdParty/$1/component.json"
}
DXMT_REVISION=$(manifest dxmt version)
DXMT_URL=$(manifest dxmt source.url)
DXMT_SHA256=$(manifest dxmt source.sha256)
DXN_REVISION=$(manifest directx-native version)
DXN_URL=$(manifest directx-native source.url)
DXN_SHA256=$(manifest directx-native source.sha256)
LLVM_VERSION=$(manifest llvm version)
LLVM_URL=$(manifest llvm source.url)
LLVM_SHA256=$(manifest llvm source.sha256)
DIRECTX_HEADERS_URL="https://github.com/misyltoad/mingw-directx-headers/archive/$DIRECTX_HEADERS_REVISION.tar.gz"

mkdir -p "$work/downloads" "$work/logs"

logged() {
    name=$1
    shift
    if ! "$@" >"$work/logs/$name.log" 2>&1; then
        tail -n 30 "$work/logs/$name.log" >&2
        fail "$name failed; its log is $work/logs/$name.log"
    fi
}

fetch() {
    if ! echo "$3  $work/downloads/$2" | shasum -a 256 -c -s 2>/dev/null; then
        step "downloading $1"
        curl --fail --silent --show-error --location "$1" --output "$work/downloads/$2"
        echo "$3  $work/downloads/$2" | shasum -a 256 -c -s ||
            fail "$1 does not have the SHA-256 its pin names"
    fi
}

# Into a new folder, the archive's top folder stripped, or only the folders named after the folder.
unpack() {
    folder=$1
    archive=$2
    shift 2
    rm -rf "$folder"
    mkdir -p "$folder"
    tar -xf "$work/downloads/$archive" -C "$folder" --strip-components 1 "$@"
}

fetch "$DXMT_URL" "dxmt-$DXMT_REVISION.tar.gz" "$DXMT_SHA256"
unpack "$work/source/dxmt" "dxmt-$DXMT_REVISION.tar.gz"
fetch "$DIRECTX_HEADERS_URL" "mingw-directx-headers-$DIRECTX_HEADERS_REVISION.tar.gz" "$DIRECTX_HEADERS_SHA256"
unpack "$work/source/dxmt/include/native/directx" "mingw-directx-headers-$DIRECTX_HEADERS_REVISION.tar.gz"
# directx-native where DXMT's wrap file expects it, at the commit the file names; Meson downloads nothing.
wrap_revision=$(sed -n 's/^revision *= *//p' "$work/source/dxmt/subprojects/directx-native.wrap")
[ "$wrap_revision" = "$DXN_REVISION" ] ||
    fail "DXMT's wrap file names directx-native $wrap_revision, ThirdParty/directx-native $DXN_REVISION"
fetch "$DXN_URL" "directx-native-$DXN_REVISION.tar.gz" "$DXN_SHA256"
unpack "$work/source/dxmt/subprojects/directx-native" "directx-native-$DXN_REVISION.tar.gz"
# LLVM's libraries that DXMT's src/airconv/meson.build links, and its headers, in their own prefix, kept while the pin,
# the libraries and these options stay: the longest step.
llvm="$work/llvm"
llvm_libraries=$(grep -o "'-lLLVM[A-Za-z]*'" "$work/source/dxmt/src/airconv/meson.build" | tr -d "'" | sed 's/^-l//' |
    sort -u | tr '\n' ' ')
[ -n "$llvm_libraries" ] || fail "DXMT's src/airconv/meson.build names no LLVM library"
llvm_options="-DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64
    -DCMAKE_OSX_DEPLOYMENT_TARGET=$DEPLOYMENT_TARGET -DCMAKE_CXX_FLAGS=-D_LIBCPP_KEEP_TRANSITIVE_INCLUDES_LLVM23
    -DLLVM_TARGETS_TO_BUILD= -DLLVM_BUILD_TOOLS=OFF -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF
    -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_DOCS=OFF -DLLVM_ENABLE_BINDINGS=OFF -DLLVM_ENABLE_ASSERTIONS=OFF
    -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_TERMINFO=OFF
    -DLLVM_ENABLE_LIBEDIT=OFF -DLLVM_ENABLE_LIBPFM=OFF -DLLVM_VERSION_PRINTER_SHOW_HOST_TARGET_INFO=OFF"
llvm_stamp="$LLVM_SHA256 $(echo "$llvm_options $llvm_libraries" | shasum -a 256 | cut -c 1-64)"
if [ "$(cat "$llvm/osmates-build" 2>/dev/null)" != "$llvm_stamp" ]; then
    fetch "$LLVM_URL" "llvm-project-$LLVM_VERSION.src.tar.xz" "$LLVM_SHA256"
    step "building LLVM $LLVM_VERSION's libraries; see .build/dxmt/logs/llvm-build.log"
    unpack "$work/source/llvm" "llvm-project-$LLVM_VERSION.src.tar.xz" "llvm-project-$LLVM_VERSION.src/llvm" \
        "llvm-project-$LLVM_VERSION.src/cmake"
    rm -rf "$llvm" "$work/build/llvm"
    # shellcheck disable=SC2086
    logged llvm-setup cmake -S "$work/source/llvm/llvm" -B "$work/build/llvm" -G Ninja \
        -DCMAKE_INSTALL_PREFIX="$llvm" $llvm_options
    # shellcheck disable=SC2086
    logged llvm-build ninja -C "$work/build/llvm" $llvm_libraries
    logged llvm-install-headers cmake --install "$work/build/llvm" --component llvm-headers
    for library in $llvm_libraries; do
        logged "llvm-install-$library" cmake --install "$work/build/llvm" --component "$library"
    done
    echo "$llvm_stamp" >"$llvm/osmates-build"
    rm -rf "$work/build/llvm" "$work/source/llvm"
fi

rm -rf "$work/build/dxmt"
step "building DXMT $DXMT_REVISION"
# Direct3D 12 is in every build; only a Debug build's switch lets a guest reach it (ADR-0193's Windows amendment).
logged dxmt-setup meson setup "$work/build/dxmt" "$work/source/dxmt" --buildtype release --wrap-mode nodownload \
    -Dnative_llvm_path="$llvm" -Denable_d3d12=true
logged dxmt-compile meson compile -C "$work/build/dxmt" dxmt-native

step "packaging $output"
rm -rf "$stage"
mkdir -p "$stage"
install -m 0755 "$work/build/dxmt/src/dxmt-native/libdxmt-native.dylib" "$stage/libdxmt-native.dylib"
[ "$(otool -D "$stage/libdxmt-native.dylib" | sed -n 2p)" = @rpath/libdxmt-native.dylib ] ||
    install_name_tool -id @rpath/libdxmt-native.dylib "$stage/libdxmt-native.dylib"
# It goes into a bundle as it is: it may link nothing but macOS.
foreign=$(otool -L "$stage/libdxmt-native.dylib" | awk 'NR > 2 { print $1 }' | grep -v -e '^/usr/lib/' \
    -e '^/System/Library/' || true)
[ -z "$foreign" ] || fail "libdxmt-native.dylib links $foreign"
[ "$(lipo -archs "$stage/libdxmt-native.dylib")" = arm64 ] || fail "libdxmt-native.dylib is not arm64 alone"
logged sign-libdxmt-native codesign --force --sign - --timestamp=none "$stage/libdxmt-native.dylib"
logged xcframework-libdxmt-native xcodebuild -create-xcframework -library "$stage/libdxmt-native.dylib" \
    -output "$stage/libdxmt-native.xcframework"

mkdir -p "$frameworks"
rm -rf "$output"
mv "$stage/libdxmt-native.xcframework" "$output"
step "built $output; LLVM's libraries stay in $llvm for the next build"
