#!/usr/bin/env bash
set -euo pipefail

# Usage: build-guest-agent.sh <resources folder>
# Writes osmates-agent-linux-arm64, osmates-agent-windows-arm64.exe, and MacGuestTools/OSMates Agent.pkg, which installs
# OSMates Agent.app with the LaunchDaemon and the session's LaunchAgent, with the agent signed on its own beside it,
# which a new macOS machine's set-up runs (ADR-0016, ADR-0019, ADR-0028, ADR-0080, ADR-0081), GuestAgents.json, which
# lists them with their SHA-256 (ADR-0040), and
# WindowsDrivers with virtio-win's display, network and file system drivers and their license, WinFsp's installer
# and license (ADR-0030, ADR-0042, ADR-0043), and the Windows 3D driver package's zip (ADR-0193).
# When OSMATES_WINDOWS_AGENT, a build setting or an environment variable, names a file, it ships as the Windows agent
# once scripts/build/check-authenticode.sh has found it to be this build with one Authenticode signature (ADR-0089).
# OSMATES_AGENT_FEATURES names Cargo features, built in a target folder of their own: `make update-variant` sets
# build-variant, which gives the agents another build with the same protocol (ADR-0093).

if [[ $# -ne 1 ]]; then
    echo "usage: $0 <resources folder>" >&2
    exit 64
fi
mkdir -p "$1/MacGuestTools"
OUTPUT="$(cd "$1" && pwd)"
CRATE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../osmates-agent" && pwd)"
SIGNED_WINDOWS=""
if [[ -n "${OSMATES_WINDOWS_AGENT:-}" ]]; then
    SIGNED_WINDOWS="$(cd "$(dirname "$OSMATES_WINDOWS_AGENT")" && pwd)/$(basename "$OSMATES_WINDOWS_AGENT")"
fi
# Xcode's identity when it signs the app; ad hoc otherwise, as in CI.
IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"

# Xcode runs build phases with a PATH that lacks rustup's.
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
if ! command -v cargo >/dev/null; then
    echo "error: the guest agent needs Rust; install rustup from https://rustup.rs" >&2
    exit 1
fi

# The crate's Cargo configuration links the Windows build with it, and names the PipeWire helper the Linux agent
# carries (ADR-0246).
"$CRATE/../scripts/build/fetch-llvm-mingw.sh" "$CRATE/../.build/llvm-mingw"
"$CRATE/../scripts/build/build-pipewire-helper.sh" "$CRATE/../.build/pipewire-helper"

# Cargo reads .cargo/config.toml from the working directory, not from the manifest path.
cd "$CRATE"
FEATURES="${OSMATES_AGENT_FEATURES:-}"
TARGET_DIR=target
if [[ -n "$FEATURES" ]]; then
    TARGET_DIR="target/features-${FEATURES//[^a-z0-9-]/_}"
fi
# Panic messages name the dependencies' and the standard library's sources, in the builder's Cargo and rustup
# folders, or under /rustc/<commit> without rust-src. Fixed names make a commit's build the same on any Mac
# (ADR-0040). RUSTFLAGS would replace the crate's own flags for the target; --config adds to them.
SOURCES="$(rustc --print sysroot)/lib/rustlib/src/rust"
COMMIT="$(rustc -vV | sed -n 's/^commit-hash: //p')"
build() {
    local remap="[\"--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=/cargo\", "
    remap+="\"--remap-path-prefix=$SOURCES=/rustc/$COMMIT\"]"
    cargo build --release --locked --target "$1" --config "target.$1.rustflags=$remap" --target-dir "$TARGET_DIR" \
        ${FEATURES:+--features "$FEATURES"}
}
build aarch64-unknown-linux-musl
build aarch64-pc-windows-gnullvm
MACOSX_DEPLOYMENT_TARGET=27.0 build aarch64-apple-darwin
install -m 0755 "$TARGET_DIR/aarch64-unknown-linux-musl/release/osmates-agent" "$OUTPUT/osmates-agent-linux-arm64"
WINDOWS="$TARGET_DIR/aarch64-pc-windows-gnullvm/release/osmates-agent.exe"
if [[ -n "$SIGNED_WINDOWS" ]]; then
    "$CRATE/../scripts/build/check-authenticode.sh" "$WINDOWS" "$SIGNED_WINDOWS"
    WINDOWS="$SIGNED_WINDOWS"
fi
install -m 0755 "$WINDOWS" "$OUTPUT/osmates-agent-windows-arm64.exe"

DRIVERS="$CRATE/../ThirdParty/virtio-win"
for driver in viogpudo netkvm viofs; do
    mkdir -p "$OUTPUT/WindowsDrivers/$driver"
    install -m 0644 "$DRIVERS/$driver"/* "$OUTPUT/WindowsDrivers/$driver/"
done
install -m 0644 "$DRIVERS/LICENSE" "$OUTPUT/WindowsDrivers/virtio-win-LICENSE.txt"
# The file a component's manifest names under `source`, downloaded once into .build/<component> and kept while its
# SHA-256 is the manifest's; prints its path.
release_file() {
    local manifest="$CRATE/../ThirdParty/$1/component.json" url sha256 file
    url="$(plutil -extract source.url raw -o - "$manifest")"
    sha256="$(plutil -extract source.sha256 raw -o - "$manifest")"
    file="$CRATE/../.build/$1/$(basename "$url")"
    if ! echo "$sha256  $file" | shasum -a 256 -c -s 2>/dev/null; then
        mkdir -p "$(dirname "$file")"
        # Late in a release's build, so a broken download gets a second try.
        curl --fail --silent --show-error --location --retry 3 --retry-all-errors --output "$file.download" "$url"
        echo "$sha256  $file.download" | shasum -a 256 -c -s ||
            curl --fail --silent --show-error --location --retry 3 --retry-all-errors --output "$file.download" "$url"
        if ! echo "$sha256  $file.download" | shasum -a 256 -c -s; then
            echo "error: $url does not have the SHA-256 ThirdParty/$1/component.json names" >&2
            rm -f "$file.download"
            exit 1
        fi
        mv "$file.download" "$file"
    fi
    printf '%s\n' "$file"
}
INSTALLER="$(release_file winfsp)"
mkdir -p "$OUTPUT/WindowsDrivers/winfsp"
install -m 0644 "$INSTALLER" "$CRATE/../ThirdParty/winfsp/License.txt" "$OUTPUT/WindowsDrivers/winfsp/"
PACKAGE="$(release_file viogpu3d)"
mkdir -p "$OUTPUT/WindowsDrivers/viogpu3d"
install -m 0644 "$PACKAGE" "$OUTPUT/WindowsDrivers/viogpu3d/"

UNSIGNED="$CRATE/$TARGET_DIR/aarch64-apple-darwin/release/osmates-agent"
mkdir -p target/macos-signed
# `make agent-variant` signs its package with the identity the app's last build used.
printf '%s' "$IDENTITY" >target/macos-signed/identity
AGENT="$("$CRATE/../scripts/build/package-mac-agent.sh" "$UNSIGNED" "$OUTPUT/MacGuestTools/OSMates Agent.pkg" \
    "$CRATE/target/macos-signed" | tail -1)"
# The set-up runs the agent from the share, outside a bundle, so it is signed on its own as well: a bundle's
# executable copied out of it fails codesign's check. A signature made with an identity carries the time it was made;
# each signing keeps its own copy, signed again only when the binary changes. An ad hoc signature has no time.
SIGNING=(--force --sign "$IDENTITY" --options runtime --identifier com.osmates.agent)
# Notarization needs a secure timestamp, which needs the network: only a release asks for one (ADR-0083).
if [[ "${EXPANDED_CODE_SIGN_IDENTITY_NAME:-}" == "Developer ID Application:"* ]]; then
    SIGNING+=(--timestamp)
fi
SIGNED="$CRATE/target/macos-signed/$(printf '%s' "${SIGNING[*]}" | shasum -a 256 | cut -c 1-16)"
BINARY="$(shasum -a 256 "$UNSIGNED" | cut -d ' ' -f 1)"
if [[ ! -f "$SIGNED/osmates-agent" || "$(cat "$SIGNED/unsigned" 2>/dev/null)" != "$BINARY" ]]; then
    mkdir -p "$SIGNED"
    install -m 0755 "$UNSIGNED" "$SIGNED/osmates-agent.unsigned"
    codesign "${SIGNING[@]}" "$SIGNED/osmates-agent.unsigned"
    mv "$SIGNED/osmates-agent.unsigned" "$SIGNED/osmates-agent"
    printf '%s' "$BINARY" > "$SIGNED/unsigned"
fi
install -m 0755 "$SIGNED/osmates-agent" "$OUTPUT/MacGuestTools/osmates-agent"
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)"

# After any signing, the Windows agent's Authenticode included: the hashes are of the files as they ship.
sha256() {
    shasum -a 256 "$1" | cut -d ' ' -f 1
}
entry() {
    printf '    {"system": "%s", "architecture": "aarch64", "version": "%s", "file": "%s", "sha256": "%s", ' \
        "$1" "$VERSION" "$2" "$(sha256 "$OUTPUT/$2")"
    printf '"agentSHA256": "%s"}' "$(sha256 "$3")"
}
{
    printf '{\n  "agents": [\n'
    entry linux osmates-agent-linux-arm64 "$OUTPUT/osmates-agent-linux-arm64"
    printf ',\n'
    entry windows osmates-agent-windows-arm64.exe "$OUTPUT/osmates-agent-windows-arm64.exe"
    printf ',\n'
    entry macOS "MacGuestTools/OSMates Agent.pkg" "$AGENT"
    printf '\n  ]\n}\n'
} > "$OUTPUT/GuestAgents.json"
