#!/usr/bin/env bash
set -euo pipefail

# Usage: build-guest-agent.sh <resources folder>
# Writes osmates-agent-linux-arm64, osmates-agent-windows-arm64.exe and MacGuestTools/OSMates Agent.pkg there
# (ADR-0016, ADR-0019, ADR-0028), and WindowsDrivers with virtio-win's display driver and its license (ADR-0030).

if [[ $# -ne 1 ]]; then
    echo "usage: $0 <resources folder>" >&2
    exit 64
fi
mkdir -p "$1/MacGuestTools"
OUTPUT="$(cd "$1" && pwd)"
CRATE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../osmates-agent" && pwd)"
# Xcode's identity when it signs the app; ad hoc otherwise, as in CI.
IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"

# Xcode runs build phases with a PATH that lacks rustup's.
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
if ! command -v cargo >/dev/null; then
    echo "error: the guest agent needs Rust; install rustup from https://rustup.rs" >&2
    exit 1
fi

# The crate's Cargo configuration links the Windows build with it.
"$CRATE/../scripts/fetch-llvm-mingw.sh" "$CRATE/../.build/llvm-mingw"

# Cargo reads .cargo/config.toml from the working directory, not from the manifest path.
cd "$CRATE"
cargo build --release --locked --target aarch64-unknown-linux-musl
cargo build --release --locked --target aarch64-pc-windows-gnullvm
MACOSX_DEPLOYMENT_TARGET=27.0 cargo build --release --locked --target aarch64-apple-darwin
install -m 0755 target/aarch64-unknown-linux-musl/release/osmates-agent "$OUTPUT/osmates-agent-linux-arm64"
install -m 0755 target/aarch64-pc-windows-gnullvm/release/osmates-agent.exe "$OUTPUT/osmates-agent-windows-arm64.exe"

DRIVERS="$CRATE/../ThirdParty/virtio-win"
mkdir -p "$OUTPUT/WindowsDrivers/viogpudo"
install -m 0644 "$DRIVERS"/viogpudo/* "$OUTPUT/WindowsDrivers/viogpudo/"
install -m 0644 "$DRIVERS/LICENSE" "$OUTPUT/WindowsDrivers/virtio-win-LICENSE.txt"

PACKAGE="$CRATE/target/macos-package"
rm -rf "$PACKAGE"
mkdir -p "$PACKAGE/root/Library/Application Support/OSMates" "$PACKAGE/root/Library/LaunchDaemons" "$PACKAGE/scripts"
AGENT="$PACKAGE/root/Library/Application Support/OSMates/osmates-agent"
install -m 0755 target/aarch64-apple-darwin/release/osmates-agent "$AGENT"
codesign --force --sign "$IDENTITY" --options runtime --identifier com.osmates.agent "$AGENT"
install -m 0644 macos/com.osmates.agent.plist "$PACKAGE/root/Library/LaunchDaemons/"
install -m 0755 macos/postinstall "$PACKAGE/scripts/"
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)"
pkgbuild --quiet --root "$PACKAGE/root" --scripts "$PACKAGE/scripts" --identifier com.osmates.agent \
    --version "$VERSION" --install-location / "$OUTPUT/MacGuestTools/OSMates Agent.pkg"
