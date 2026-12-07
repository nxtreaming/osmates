#!/bin/sh
# Builds the renderer of accelerated guests: CVirgl.xcframework, virglrenderer with vrend, Venus and the Direct3D
# renderer, and libepoxy, as one static library with its headers and module map, and the Vulkan headers as the module
# CVulkan for the driver's tests; beside it libEGL.xcframework and libGLESv2.xcframework, ANGLE's EGL and OpenGL ES on
# Metal, libvulkan.xcframework, the Khronos Vulkan loader, and libvulkan_kosmickrisp.xcframework, Mesa's Vulkan driver
# on Metal, as dynamic libraries signed ad hoc; and the folder RenderServer, with virglrenderer's render server signed
# ad hoc and the driver manifest the loader reads.
# Needs CPython 3.10 to 3.14, meson, ninja, cmake, pkg-config, LLVM with SPIRV-LLVM-Translator and SPIRV-Tools for
# Mesa's OpenCL C compiler, and Xcode's Metal Toolchain; ANGLE takes up to 30 GB of disk.
# Usage: scripts/build/build-virgl.sh <path of CVirgl.xcframework>
set -eu

DEPLOYMENT_TARGET=26.4
# gclient comes from the depot_tools commit ANGLE's DEPS pins as third_party/depot_tools.
DEPOT_TOOLS_REVISION=3de62e5b4fe72ecae5eff72356d0527eccb3b8c0
ANGLE_DISK_GB=30
# The Vulkan headers of the loader's own release, which it builds against; they put no code of their own into it.
VULKAN_HEADERS_SHA256=4a078be12bef21cfebc09d878b77a63cff9d68f899254a0b00d0e37ef73e7f7e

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
need meson "brew install meson"
need ninja "brew install ninja"
need cmake "brew install cmake"
need pkg-config "brew install pkgconf"
xcrun metal --version >/dev/null 2>&1 ||
    fail "Xcode's Metal Toolchain is missing, which ANGLE's build needs; xcodebuild -downloadComponent MetalToolchain"
# Homebrew keeps LLVM out of the PATH.
llvm_config=${LLVM_CONFIG:-$(command -v llvm-config 2>/dev/null || true)}
if [ -z "$llvm_config" ] && command -v brew >/dev/null 2>&1; then
    llvm_config="$(brew --prefix llvm 2>/dev/null)/bin/llvm-config"
fi
[ -x "$llvm_config" ] ||
    fail "llvm-config is missing, which Mesa's OpenCL C compiler needs; brew install llvm spirv-llvm-translator" \
        "spirv-tools, or set LLVM_CONFIG"
llvm_version=$("$llvm_config" --version)
translator_version=$(pkg-config --modversion LLVMSPIRVLib 2>/dev/null) ||
    fail "SPIRV-LLVM-Translator is missing; brew install spirv-llvm-translator"
[ "${translator_version%.*.*}" = "${llvm_version%.*}" ] ||
    fail "SPIRV-LLVM-Translator $translator_version is not for LLVM $llvm_version; set LLVM_CONFIG to its LLVM"
pkg-config --exists SPIRV-Tools || fail "SPIRV-Tools is missing; brew install spirv-tools"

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
VENUS_REVISION=$(manifest venus-protocol version)
VENUS_URL=$(manifest venus-protocol source.url)
VENUS_SHA256=$(manifest venus-protocol source.sha256)
DXN_REVISION=$(manifest directx-native version)
DXN_URL=$(manifest directx-native source.url)
DXN_SHA256=$(manifest directx-native source.sha256)
MESA_REVISION=$(manifest mesa version)
MESA_URL=$(manifest mesa source.url)
MESA_SHA256=$(manifest mesa source.sha256)
LOADER_REVISION=$(manifest vulkan-loader version)
LOADER_URL=$(manifest vulkan-loader source.url)
LOADER_SHA256=$(manifest vulkan-loader source.sha256)
VULKAN_HEADERS_URL="https://github.com/KhronosGroup/Vulkan-Headers/archive/refs/tags/$LOADER_REVISION.tar.gz"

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

# Into $work/source/<id>, or the folder a third argument names.
unpack() {
    folder=${3:-$work/source/$1}
    rm -rf "$folder"
    mkdir -p "$folder"
    tar -xf "$work/downloads/$2" -C "$folder" --strip-components 1
}

# The code generators' Python packages, as wheels checked by their SHA-256, in an environment first on the PATH.
requirements="$root/scripts/build/virgl-requirements.txt"
python="$work/python"
if ! cmp -s "$requirements" "$python/requirements.txt"; then
    interpreter=
    for candidate in python3 python3.14 python3.13 python3.12 python3.11 python3.10; do
        if command -v "$candidate" >/dev/null 2>&1 &&
            "$candidate" -c 'import sys; sys.exit(not (3, 10) <= sys.version_info[:2] <= (3, 14))' 2>/dev/null; then
            interpreter=$(command -v "$candidate")
            break
        fi
    done
    [ -n "$interpreter" ] || fail "the code generators need CPython 3.10 to 3.14 on the PATH; brew install python@3.14"
    step "making the Python environment of the code generators"
    rm -rf "$python"
    logged python-venv "$interpreter" -m venv "$python"
    logged python-install "$python/bin/pip" install --disable-pip-version-check --require-hashes --only-binary=:all: \
        --no-deps -r "$requirements"
    logged python-check "$python/bin/pip" check --disable-pip-version-check
    cp "$requirements" "$python/requirements.txt"
fi
export PATH="$python/bin:$PATH"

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

# The Khronos loader, which finds the driver through the manifest the render server's environment names.
fetch "$VULKAN_HEADERS_URL" "Vulkan-Headers-$LOADER_REVISION.tar.gz" "$VULKAN_HEADERS_SHA256"
unpack vulkan-headers "Vulkan-Headers-$LOADER_REVISION.tar.gz"
step "installing the Vulkan headers of $LOADER_REVISION"
logged vulkan-headers-setup cmake -S "$work/source/vulkan-headers" -B "$work/build/vulkan-headers" -G Ninja \
    -DCMAKE_INSTALL_PREFIX="$work/prefix" -DVULKAN_HEADERS_ENABLE_MODULE=OFF -DVULKAN_HEADERS_ENABLE_TESTS=OFF
logged vulkan-headers-install cmake --install "$work/build/vulkan-headers"
fetch "$LOADER_URL" "Vulkan-Loader-$LOADER_REVISION.tar.gz" "$LOADER_SHA256"
unpack vulkan-loader "Vulkan-Loader-$LOADER_REVISION.tar.gz"
step "building the Vulkan loader $LOADER_REVISION"
logged vulkan-loader-setup cmake -S "$work/source/vulkan-loader" -B "$work/build/vulkan-loader" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$work/prefix" -DCMAKE_PREFIX_PATH="$work/prefix" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" -DBUILD_TESTS=OFF \
    -DUPDATE_DEPS=OFF -DBUILD_WERROR=OFF
logged vulkan-loader-build cmake --build "$work/build/vulkan-loader"
logged vulkan-loader-install cmake --install "$work/build/vulkan-loader"

# KosmicKrisp in two stages, as Mesa cross-builds: its shader compilers with LLVM, then the driver without LLVM.
fetch "$MESA_URL" "mesa-$MESA_REVISION.tar.gz" "$MESA_SHA256"
unpack mesa "mesa-$MESA_REVISION.tar.gz"
mesa_options="--buildtype release -Db_ndebug=true -Dplatforms=macos -Dvulkan-drivers=kosmickrisp -Dgallium-drivers=
    -Dopengl=false -Dgles1=disabled -Dgles2=disabled -Dglx=disabled -Degl=disabled -Dgbm=disabled -Dzstd=disabled
    -Dxmlconfig=disabled -Dexpat=disabled -Dvalgrind=disabled -Dlibunwind=disabled -Dbuild-tests=false"
cat >"$work/build/mesa-native.ini" <<EOF
[binaries]
llvm-config = '$llvm_config'
EOF
step "building the shader compilers of Mesa $MESA_REVISION; see .build/virgl/logs/mesa-tools-compile.log"
logged mesa-tools-setup meson setup "$work/build/mesa-tools" "$work/source/mesa" \
    --native-file "$work/build/mesa-native.ini" $mesa_options -Dllvm=enabled -Dmesa-clc=enabled \
    -Dprecomp-compiler=enabled
logged mesa-tools-compile ninja -C "$work/build/mesa-tools" src/compiler/clc/mesa_clc \
    src/compiler/spirv/vtn_bindgen2 src/kosmickrisp/clc/kk_clc
mkdir -p "$work/build/mesa-bin" "$work/build/empty-pkgconfig"
for tool in compiler/clc/mesa_clc compiler/spirv/vtn_bindgen2 kosmickrisp/clc/kk_clc; do
    ln -sf "$work/build/mesa-tools/src/$tool" "$work/build/mesa-bin/"
done
step "building KosmicKrisp from Mesa $MESA_REVISION; see .build/virgl/logs/mesa-compile.log"
logged mesa-setup env PATH="$work/build/mesa-bin:$PATH" PKG_CONFIG_LIBDIR="$work/build/empty-pkgconfig" \
    meson setup "$work/build/mesa" "$work/source/mesa" $mesa_options -Dllvm=disabled -Dspirv-tools=disabled \
    -Dmesa-clc=system -Dprecomp-compiler=system -Dshader-cache=disabled
logged mesa-compile meson compile -C "$work/build/mesa" vulkan_kosmickrisp kosmickrisp_mesa_icd

fetch "$EPOXY_URL" "libepoxy-$EPOXY_REVISION.tar.gz" "$EPOXY_SHA256"
unpack libepoxy "libepoxy-$EPOXY_REVISION.tar.gz"
step "building libepoxy $EPOXY_REVISION"
logged epoxy-setup env PKG_CONFIG_LIBDIR="$pkgconfig" meson setup "$work/build/libepoxy" "$work/source/libepoxy" \
    --prefix "$work/prefix" --libdir lib --buildtype release --default-library static \
    -Degl=yes -Dglx=no -Dx11=false -Dtests=false -Ddocs=false
logged epoxy-install meson install -C "$work/build/libepoxy"

fetch "$VIRGL_URL" "virglrenderer-$VIRGL_REVISION.tar.gz" "$VIRGL_SHA256"
unpack virglrenderer "virglrenderer-$VIRGL_REVISION.tar.gz"
# Venus' protocol and directx-native's headers where virglrenderer's wrap files expect them; Meson downloads nothing.
subproject() {
    folder=$(sed -n 's/^directory *= *//p' "$work/source/virglrenderer/subprojects/$1.wrap")
    [ -n "$folder" ] || fail "virglrenderer's $1.wrap names no directory"
    unpack "$1" "$2" "$work/source/virglrenderer/subprojects/$folder"
}
fetch "$VENUS_URL" "venus-protocol-$VENUS_REVISION.tar.gz" "$VENUS_SHA256"
subproject venus-protocol "venus-protocol-$VENUS_REVISION.tar.gz"
fetch "$DXN_URL" "directx-native-$DXN_REVISION.tar.gz" "$DXN_SHA256"
subproject directx-native "directx-native-$DXN_REVISION.tar.gz"
step "building virglrenderer $VIRGL_REVISION with Venus, the Direct3D renderer and its render server"
# The library forks and execs a render server from its prefix when the worker hands it none: /var/empty has none.
logged virgl-setup env PKG_CONFIG_LIBDIR="$work/prefix/lib/pkgconfig:$pkgconfig" meson setup \
    "$work/build/virglrenderer" "$work/source/virglrenderer" --prefix /var/empty --buildtype release \
    --default-library static --wrap-mode nodownload -Dplatforms=egl -Dvenus=true -Ddirect3d=true \
    -Drender-server-mode=process -Drender-server-worker=process '-Ddrm-renderers=[]' -Dvideo=false -Dtests=false \
    -Dfuzzer=false -Dtracing=none
# Meson puts the objects of virglrenderer's internal static libraries into this one; its test server is not needed.
logged virgl-compile meson compile -C "$work/build/virglrenderer" virglrenderer server/virgl_render_server

step "packaging $output"
rm -rf "$stage"
mkdir -p "$stage/headers/epoxy" "$stage/RenderServer"
libtool -static -no_warning_for_no_symbols -o "$stage/libCVirgl.a" \
    "$work/build/virglrenderer/src/libvirglrenderer.a" "$work/prefix/lib/libepoxy.a"
cp "$work/source/virglrenderer/src/virglrenderer.h" "$work/build/virglrenderer/src/virgl-version.h" "$stage/headers/"
cp "$work/prefix/include/epoxy/"*.h "$stage/headers/epoxy/"
cp -R "$angle/include/EGL" "$angle/include/KHR" "$angle/include/GLES2" "$angle/include/GLES3" "$stage/headers/"
mkdir -p "$stage/headers/vulkan" "$stage/headers/vk_video"
cp "$work/prefix/include/vulkan/vk_platform.h" "$work/prefix/include/vulkan/vulkan_core.h" "$stage/headers/vulkan/"
cp "$work/prefix/include/vk_video/"*.h "$stage/headers/vk_video/"
# In a folder of its own: a build copies every xcframework's headers into one include folder, CLibTPMS' module map too.
mkdir -p "$stage/headers/CVirgl"
cat >"$stage/headers/CVirgl/module.modulemap" <<'EOF'
module CVirgl {
    header "../virglrenderer.h"
    export *
}
EOF
mkdir -p "$stage/headers/CVulkan"
cat >"$stage/headers/CVulkan/module.modulemap" <<'EOF'
module CVulkan {
    header "../vulkan/vulkan_core.h"
    export *
}
EOF
# libepoxy opens libEGL.dylib and libGLESv2.dylib, and the render server libvulkan.1.dylib, by name, which dyld looks
# up as @rpath/<name>, and libEGL opens libGLESv2 from its own folder.
install -m 0755 "$angle_out/libEGL.dylib" "$stage/libEGL.dylib"
install -m 0755 "$angle_out/libGLESv2.dylib" "$stage/libGLESv2.dylib"
install -m 0755 "$work/prefix/lib/libvulkan.1.dylib" "$stage/libvulkan.1.dylib"
install -m 0755 "$work/build/mesa/src/kosmickrisp/vulkan/libvulkan_kosmickrisp.dylib" \
    "$stage/libvulkan_kosmickrisp.dylib"
for library in libEGL libGLESv2 libvulkan.1 libvulkan_kosmickrisp; do
    [ "$(otool -D "$stage/$library.dylib" | sed -n 2p)" = "@rpath/$library.dylib" ] ||
        install_name_tool -id "@rpath/$library.dylib" "$stage/$library.dylib"
done
egl_gles=$(otool -L "$stage/libEGL.dylib" | awk '$1 ~ /libGLESv2\.dylib$/ { print $1 }')
[ -z "$egl_gles" ] || [ "$egl_gles" = @rpath/libGLESv2.dylib ] ||
    install_name_tool -change "$egl_gles" @rpath/libGLESv2.dylib "$stage/libEGL.dylib"
install -m 0755 "$work/build/virglrenderer/server/virgl_render_server" "$stage/RenderServer/virgl_render_server"
# It runs from a bundle's Helpers, beside its Frameworks, and looks in no folder of this build.
otool -l "$stage/RenderServer/virgl_render_server" | awk '$1 == "cmd" { rpath = $2 == "LC_RPATH" }
    rpath && $1 == "path" { print $2 }' | while read -r rpath; do
    install_name_tool -delete_rpath "$rpath" "$stage/RenderServer/virgl_render_server"
done
install_name_tool -add_rpath @executable_path/../Frameworks "$stage/RenderServer/virgl_render_server"
# The loader and the driver go into a bundle as they are: they may link nothing but macOS.
for binary in libvulkan.1 libvulkan_kosmickrisp; do
    foreign=$(otool -L "$stage/$binary.dylib" | awk 'NR > 2 { print $1 }' | grep -v -e '^/usr/lib/' \
        -e '^/System/Library/' -e "^@rpath/$binary.dylib$" || true)
    [ -z "$foreign" ] || fail "$binary.dylib links $foreign"
done
foreign=$(otool -L "$stage/RenderServer/virgl_render_server" | awk 'NR > 1 { print $1 }' |
    grep -v -e '^/usr/lib/' -e '^/System/Library/' || true)
[ -z "$foreign" ] || fail "virgl_render_server links $foreign"
rpaths=$(otool -l "$stage/RenderServer/virgl_render_server" | awk '$1 == "cmd" { rpath = $2 == "LC_RPATH" }
    rpath && $1 == "path" { print $2 }')
[ "$rpaths" = @executable_path/../Frameworks ] || fail "virgl_render_server looks for libraries in $rpaths"
# The driver by name, which the loader opens as dyld looks a name up: in the render server's rpath, the frameworks.
mesa_icd=$(ls "$work/build/mesa/src/kosmickrisp/vulkan/"kosmickrisp_mesa_icd.*.json)
api_version=$(plutil -extract ICD.api_version raw -o - "$mesa_icd")
cat >"$stage/RenderServer/kosmickrisp_icd.json" <<EOF
{
    "file_format_version": "1.0.1",
    "ICD": {
        "library_path": "libvulkan_kosmickrisp.dylib",
        "api_version": "$api_version"
    }
}
EOF
for binary in "$stage/libCVirgl.a" "$stage/libEGL.dylib" "$stage/libGLESv2.dylib" "$stage/libvulkan.1.dylib" \
    "$stage/libvulkan_kosmickrisp.dylib" "$stage/RenderServer/virgl_render_server"; do
    [ "$(lipo -archs "$binary")" = arm64 ] || fail "$(basename "$binary") is not arm64 alone"
done
for library in libEGL libGLESv2 libvulkan.1 libvulkan_kosmickrisp; do
    logged "sign-$library" codesign --force --sign - --timestamp=none "$stage/$library.dylib"
    logged "xcframework-$library" xcodebuild -create-xcframework -library "$stage/$library.dylib" \
        -output "$stage/${library%.1}.xcframework"
done
logged sign-virgl_render_server codesign --force --sign - --timestamp=none "$stage/RenderServer/virgl_render_server"
logged xcframework-CVirgl xcodebuild -create-xcframework -library "$stage/libCVirgl.a" -headers "$stage/headers" \
    -output "$stage/CVirgl.xcframework"

# CVirgl goes last, so a run that stops before it leaves make nothing it takes as built.
mkdir -p "$frameworks"
rm -rf "$output"
for bundle in libEGL.xcframework libGLESv2.xcframework libvulkan.xcframework libvulkan_kosmickrisp.xcframework \
    RenderServer; do
    rm -rf "${frameworks:?}/$bundle"
    mv "$stage/$bundle" "$frameworks/$bundle"
done
mv "$stage/CVirgl.xcframework" "$output"
step "built $output, with libEGL, libGLESv2, libvulkan and libvulkan_kosmickrisp xcframeworks and RenderServer" \
    "beside it; ANGLE's checkout stays in $angle for the next build"
