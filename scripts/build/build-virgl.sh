#!/bin/sh
# Builds the renderer of accelerated Linux guests: CVirgl.xcframework, virglrenderer and libepoxy as one static library
# with its headers and module map, and beside it libEGL.xcframework and libGLESv2.xcframework, ANGLE's EGL and OpenGL ES
# on Metal as dynamic libraries signed ad hoc.
# Needs python3 with PyYAML, meson, ninja, pkg-config and Xcode's Metal Toolchain; ANGLE takes up to 30 GB of disk.
# Usage: scripts/build/build-virgl.sh <path of CVirgl.xcframework>
set -eu

DEPLOYMENT_TARGET=27.0
# gclient comes from the depot_tools commit ANGLE's DEPS pins as third_party/depot_tools.
DEPOT_TOOLS_REVISION=3de62e5b4fe72ecae5eff72356d0527eccb3b8c0
ANGLE_DISK_GB=30

[ $# -eq 1 ] || { echo "usage: $0 <path of CVirgl.xcframework>" >&2; exit 64; }
output=$1
frameworks=$(dirname "$output")
root=$(cd "$(dirname "$0")/../.." && pwd)
work="$root/.build/virgl"
stage="$work/package"
jobs=$(sysctl -n hw.ncpu)
export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
# vpython, CIPD and the tools gclient runs keep state, caches and temporary files outside .build by default.
export TMPDIR="$work/tmp" VPYTHON_VIRTUALENV_ROOT="$work/vpython" CIPD_CACHE_DIR="$work/cipd" \
    XDG_CACHE_HOME="$work/cache" DEPOT_TOOLS_METRICS=0

step() {
    echo "build-virgl: $*"
}

fail() {
    echo "build-virgl: error: $*" >&2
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
need git "install Xcode's command line tools with xcode-select --install"
need python3 "install Xcode's command line tools with xcode-select --install, or brew install python"
need meson "brew install meson"
need ninja "brew install ninja"
need pkg-config "brew install pkgconf"
python3 -c 'import yaml' 2>/dev/null ||
    fail "python3 has no PyYAML, which virglrenderer's build needs; python3 -m pip install --user pyyaml, or" \
        "brew install pyyaml for Homebrew's python3"
xcrun metal --version >/dev/null 2>&1 ||
    fail "Xcode's Metal Toolchain is missing, which ANGLE's build needs; xcodebuild -downloadComponent MetalToolchain"

# Each revision, URL and SHA-256 is in the component's manifest, ThirdParty/<id>/component.json (ADR-0087).
manifest() {
    plutil -extract "$2" raw -o - "$root/ThirdParty/$1/component.json"
}
ANGLE_REVISION=$(manifest angle version)
EPOXY_REVISION=$(manifest libepoxy version)
EPOXY_URL=$(manifest libepoxy source.url)
EPOXY_SHA256=$(manifest libepoxy source.sha256)
VIRGL_REVISION=$(manifest virglrenderer version)
VIRGL_URL=$(manifest virglrenderer source.url)
VIRGL_SHA256=$(manifest virglrenderer source.sha256)

mkdir -p "$work/downloads" "$work/logs" "$work/home"

logged() {
    name=$1
    shift
    if ! "$@" >"$work/logs/$name.log" 2>&1; then
        tail -n 30 "$work/logs/$name.log" >&2
        fail "$name failed; its log is $work/logs/$name.log"
    fi
}

# gsutil, which ANGLE's hooks download with, keeps its state in ~/.gsutil.
depot() {
    env HOME="$work/home" "$@"
}

fetch() {
    if ! echo "$3  $work/downloads/$2" | shasum -a 256 -c -s 2>/dev/null; then
        step "downloading $1"
        curl --fail --silent --show-error --location "$1" --output "$work/downloads/$2"
        echo "$3  $work/downloads/$2" | shasum -a 256 -c -s ||
            fail "$1 does not have the SHA-256 its component.json names"
    fi
}

apply_patches() {
    for patch in "$root/ThirdParty/$1/patches/"*.patch; do
        [ -e "$patch" ] || continue
        step "applying $1/patches/$(basename "$patch")"
        patch -p1 -F 0 -s -d "$2" -i "$patch" || fail "$(basename "$patch") does not apply to $1 $3"
    done
}

unpack() {
    rm -rf "$work/source/$1"
    mkdir -p "$work/source/$1"
    tar -xzf "$work/downloads/$2" -C "$work/source/$1" --strip-components 1
    apply_patches "$1" "$work/source/$1" "$3"
}

# ANGLE: the checkout `fetch angle` makes, pinned to the manifest's revision, built with GN and Ninja for Metal alone.
angle="$work/angle"
angle_out="$angle/out/osmates"
if [ ! -d "$angle/.git" ]; then
    mkdir -p "$angle"
    free=$(df -k "$angle" | awk 'NR == 2 { print int($4 / 1048576) }')
    [ "$free" -ge "$ANGLE_DISK_GB" ] ||
        fail "ANGLE's checkout and build take up to $ANGLE_DISK_GB GB and $free GB are free"
fi
depot_tools="$work/depot_tools"
if [ "$(git -C "$depot_tools" rev-parse HEAD 2>/dev/null)" != "$DEPOT_TOOLS_REVISION" ]; then
    step "fetching depot_tools $DEPOT_TOOLS_REVISION"
    rm -rf "$depot_tools"
    git init --quiet "$depot_tools"
    git -C "$depot_tools" fetch --quiet --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git \
        "$DEPOT_TOOLS_REVISION"
    git -C "$depot_tools" checkout --quiet --detach FETCH_HEAD
fi
# A commit ID hashes its whole tree, so this checks every tracked file before any of them runs.
if [ "$(git -C "$depot_tools" rev-parse HEAD)" != "$DEPOT_TOOLS_REVISION" ] || ! git -C "$depot_tools" diff --quiet HEAD
then
    fail "depot_tools is not the commit $DEPOT_TOOLS_REVISION; rm -rf $depot_tools and run again"
fi
(
    export PATH="$depot_tools:$PATH" DEPOT_TOOLS_UPDATE=0
    cd "$angle"
    step "fetching ANGLE $ANGLE_REVISION and its dependencies with gclient, the longest step;" \
        "see .build/virgl/logs/gclient-sync.log"
    logged gclient-config depot gclient config --spec "solutions = [{
    'name': '.',
    'url': 'https://chromium.googlesource.com/angle/angle.git@$ANGLE_REVISION',
    'deps_file': 'DEPS',
    'custom_vars': {},
}]"
    logged gclient-sync depot gclient sync --nohooks --no-history --shallow --reset --delete_unversioned_trees \
        --jobs "$jobs"
    # gclient takes each dependency at the commit, CIPD instance or SHA-256 this revision's DEPS names.
    [ "$(git rev-parse HEAD)" = "$ANGLE_REVISION" ] ||
        fail "gclient left ANGLE at another revision than $ANGLE_REVISION"
    logged gclient-runhooks depot gclient runhooks
    apply_patches angle "$angle" "$ANGLE_REVISION"
    step "building ANGLE's libEGL and libGLESv2 for Metal; see .build/virgl/logs/angle-ninja.log"
    logged gn-gen buildtools/mac/gn gen out/osmates --args="
        target_os=\"mac\" target_cpu=\"arm64\" is_debug=false is_component_build=false symbol_level=0
        mac_deployment_target=\"$DEPLOYMENT_TARGET\" mac_min_system_version=\"$DEPLOYMENT_TARGET\"
        use_system_xcode=true use_custom_libcxx=false use_siso=false treat_warnings_as_errors=false
        angle_build_all=false angle_has_frame_capture=false angle_enable_abseil=false angle_enable_perfetto=false
        angle_enable_metal=true angle_enable_gl=false angle_enable_vulkan=false angle_enable_swiftshader=false
        angle_enable_wgpu=false angle_enable_null=false angle_enable_cl=false"
    logged angle-ninja third_party/ninja/ninja -C out/osmates libEGL libGLESv2
)

# virglrenderer and libepoxy find ANGLE's headers and libraries through these.
pkgconfig="$work/pkgconfig"
mkdir -p "$pkgconfig"
cat >"$pkgconfig/egl.pc" <<EOF
Name: egl
Description: ANGLE's EGL
Version: 1.5
Libs: -L$angle_out -lEGL
Cflags: -I$angle/include
EOF
cat >"$pkgconfig/glesv2.pc" <<EOF
Name: glesv2
Description: ANGLE's OpenGL ES
Version: 3.0
Libs: -L$angle_out -lGLESv2
Cflags: -I$angle/include
EOF

rm -rf "$work/build" "$work/prefix"
fetch "$EPOXY_URL" "libepoxy-$EPOXY_REVISION.tar.gz" "$EPOXY_SHA256"
unpack libepoxy "libepoxy-$EPOXY_REVISION.tar.gz" "$EPOXY_REVISION"
step "building libepoxy $EPOXY_REVISION"
logged epoxy-setup env PKG_CONFIG_LIBDIR="$pkgconfig" meson setup "$work/build/libepoxy" "$work/source/libepoxy" \
    --prefix "$work/prefix" --libdir lib --buildtype release --default-library static \
    -Degl=yes -Dglx=no -Dx11=false -Dtests=false -Ddocs=false
logged epoxy-install meson install -C "$work/build/libepoxy"

fetch "$VIRGL_URL" "virglrenderer-$VIRGL_REVISION.tar.gz" "$VIRGL_SHA256"
unpack virglrenderer "virglrenderer-$VIRGL_REVISION.tar.gz" "$VIRGL_REVISION"
step "building virglrenderer $VIRGL_REVISION"
logged virgl-setup env PKG_CONFIG_LIBDIR="$work/prefix/lib/pkgconfig:$pkgconfig" meson setup \
    "$work/build/virglrenderer" "$work/source/virglrenderer" --buildtype release --default-library static \
    -Dplatforms=egl -Dvenus=false '-Ddrm-renderers=[]' -Dvideo=false -Dtests=false -Dfuzzer=false -Dtracing=none
# Meson puts the objects of virglrenderer's internal static libraries into this one; its test server is not needed.
logged virgl-compile meson compile -C "$work/build/virglrenderer" virglrenderer

step "packaging $output"
rm -rf "$stage"
mkdir -p "$stage/headers/epoxy"
libtool -static -no_warning_for_no_symbols -o "$stage/libCVirgl.a" \
    "$work/build/virglrenderer/src/libvirglrenderer.a" "$work/prefix/lib/libepoxy.a"
cp "$work/source/virglrenderer/src/virglrenderer.h" "$work/build/virglrenderer/src/virgl-version.h" "$stage/headers/"
cp "$work/prefix/include/epoxy/"*.h "$stage/headers/epoxy/"
cp -R "$angle/include/EGL" "$angle/include/KHR" "$angle/include/GLES2" "$angle/include/GLES3" "$stage/headers/"
# In a folder of its own: a build copies every xcframework's headers into one include folder, CLibTPMS' module map too.
mkdir -p "$stage/headers/CVirgl"
cat >"$stage/headers/CVirgl/module.modulemap" <<'EOF'
module CVirgl {
    header "../virglrenderer.h"
    export *
}
EOF
# libepoxy opens libEGL.dylib and libGLESv2.dylib by name, which dyld looks up as @rpath/<name>, and libEGL opens
# libGLESv2 from its own folder.
for library in libEGL libGLESv2; do
    install -m 0755 "$angle_out/$library.dylib" "$stage/$library.dylib"
    [ "$(otool -D "$stage/$library.dylib" | sed -n 2p)" = "@rpath/$library.dylib" ] ||
        install_name_tool -id "@rpath/$library.dylib" "$stage/$library.dylib"
done
egl_gles=$(otool -L "$stage/libEGL.dylib" | awk '$1 ~ /libGLESv2\.dylib$/ { print $1 }')
[ -z "$egl_gles" ] || [ "$egl_gles" = @rpath/libGLESv2.dylib ] ||
    install_name_tool -change "$egl_gles" @rpath/libGLESv2.dylib "$stage/libEGL.dylib"
for binary in "$stage/libCVirgl.a" "$stage/libEGL.dylib" "$stage/libGLESv2.dylib"; do
    [ "$(lipo -archs "$binary")" = arm64 ] || fail "$(basename "$binary") is not arm64 alone"
done
for library in libEGL libGLESv2; do
    logged "sign-$library" codesign --force --sign - --timestamp=none "$stage/$library.dylib"
    logged "xcframework-$library" xcodebuild -create-xcframework -library "$stage/$library.dylib" \
        -output "$stage/$library.xcframework"
done
logged xcframework-CVirgl xcodebuild -create-xcframework -library "$stage/libCVirgl.a" -headers "$stage/headers" \
    -output "$stage/CVirgl.xcframework"

# CVirgl goes last, so a run that stops before it leaves make nothing it takes as built.
mkdir -p "$frameworks"
rm -rf "$output"
for library in libEGL libGLESv2; do
    rm -rf "$frameworks/$library.xcframework"
    mv "$stage/$library.xcframework" "$frameworks/$library.xcframework"
done
mv "$stage/CVirgl.xcframework" "$output"
step "built $output, with libEGL.xcframework and libGLESv2.xcframework beside it;" \
    "ANGLE's checkout stays in $angle for the next build"
