#!/usr/bin/env bash
set -euo pipefail

# Usage: build-guest-agent.sh <output path>

if [[ $# -ne 1 ]]; then
    echo "usage: $0 <output path>" >&2
    exit 64
fi
mkdir -p "$(dirname "$1")"
OUTPUT="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
TARGET="aarch64-unknown-linux-musl"
CRATE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../osmates-agent" && pwd)"

# Xcode runs build phases with a PATH that lacks rustup's.
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
if ! command -v cargo >/dev/null; then
    echo "error: the guest agent needs Rust; install rustup from https://rustup.rs" >&2
    exit 1
fi

# Cargo reads .cargo/config.toml from the working directory, not from the manifest path.
cd "$CRATE"
cargo build --release --locked --target "$TARGET"
install -m 0755 "target/$TARGET/release/osmates-agent" "$OUTPUT"
