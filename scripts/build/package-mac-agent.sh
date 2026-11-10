#!/usr/bin/env bash
set -euo pipefail

# Usage: package-mac-agent.sh <unsigned executable> <output .pkg> <signed copies folder>
# Makes OSMates Agent.app around the macOS agent and osmates-capture, the ScreenCaptureKit program a view of the
# machine runs, signs it, and writes the package that installs it with the LaunchDaemon and the session's LaunchAgent
# (ADR-0019, ADR-0040, ADR-0081, ADR-0174). Prints the signed bundle's executable, whose SHA-256 is the agent's build:
# its signature seals the bundle's other code, so a changed capture changes the build too. The identity is Xcode's when
# it builds the app, else the one the app's last build used, which build-guest-agent.sh records, so
# `make agent-variant` signs as the app does; ad hoc without either.

if [[ $# -ne 3 ]]; then
    echo "usage: $0 <unsigned executable> <output .pkg> <signed copies folder>" >&2
    exit 64
fi
UNSIGNED="$1"
OUTPUT="$2"
CRATE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../osmates-agent" && pwd)"
ICON="$CRATE/../Icon/OSMates.icon"
RECORDED="$CRATE/target/macos-signed/identity"
IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" && -f "$RECORDED" ]]; then
    IDENTITY="$(cat "$RECORDED")"
fi
IDENTITY="${IDENTITY:--}"

# codesign's default designated requirement: a grant made to one build holds for later builds of the same signing.
SIGNING=(--force --sign "$IDENTITY" --options runtime)
# Notarization needs a secure timestamp, which needs the network: only a release asks for one (ADR-0083).
if [[ "${EXPANDED_CODE_SIGN_IDENTITY_NAME:-}" == "Developer ID Application:"* ]]; then
    SIGNING+=(--timestamp)
fi
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "$CRATE/Cargo.toml" | head -1)"

digest() {
    shasum -a 256 | cut -d ' ' -f 1
}

# SwiftPM builds from a clean environment, since Xcode's build settings in it would steer the build, and without debug
# information, so no builder's path goes into the program. Its output goes to standard error: the last line printed
# is the agent's.
swift_build() {
    env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin ${DEVELOPER_DIR:+DEVELOPER_DIR="$DEVELOPER_DIR"} \
        swift build -c release --package-path "$CRATE/macos/capture" --scratch-path "$CRATE/target/macos-capture" \
        --product osmates-capture -Xswiftc -gnone "$@"
}
swift_build >&2
CAPTURE="$(swift_build --show-bin-path)/osmates-capture"

# actool takes some 20 seconds, so the icon is compiled once per change of the document.
ICON_DIGEST="$(cd "$ICON" && find . -type f -print0 | sort -z | xargs -0 shasum -a 256 | digest)"
COMPILED="$CRATE/target/macos-icon/$ICON_DIGEST"
if [[ ! -f "$COMPILED/OSMates.icns" ]]; then
    rm -rf "$COMPILED.new"
    mkdir -p "$COMPILED.new"
    xcrun actool "$ICON" --compile "$COMPILED.new" --app-icon OSMates --platform macosx --target-device mac \
        --minimum-deployment-target 27.0 --output-partial-info-plist "$COMPILED.new/partial.plist" \
        --output-format human-readable-text >/dev/null
    rm -rf "$COMPILED"
    mv "$COMPILED.new" "$COMPILED"
fi

# A signature made with an identity carries the time it was made, and the agent's build is the SHA-256 of its
# executable. Each signing keeps its own bundle, signed again only when what goes into it changes, so a build stays
# while the folder is kept. An ad hoc signature has no time.
SIGNED="$3/$(printf '%s' "${SIGNING[*]}" | digest | cut -c 1-16)"
BUNDLE="$SIGNED/OSMates Agent.app"
INPUTS="$( (shasum -a 256 "$UNSIGNED" "$CAPTURE" "$CRATE/macos/Info.plist" | cut -d ' ' -f 1
    echo "$VERSION $ICON_DIGEST") | digest)"
if [[ ! -d "$BUNDLE" || "$(cat "$SIGNED/inputs" 2>/dev/null)" != "$INPUTS" ]]; then
    NEW="$SIGNED/new/OSMates Agent.app"
    rm -rf "$SIGNED/new"
    mkdir -p "$NEW/Contents/MacOS" "$NEW/Contents/Resources"
    sed "s/__VERSION__/$VERSION/g" "$CRATE/macos/Info.plist" >"$NEW/Contents/Info.plist"
    install -m 0755 "$UNSIGNED" "$NEW/Contents/MacOS/osmates-agent"
    install -m 0755 "$CAPTURE" "$NEW/Contents/MacOS/osmates-capture"
    install -m 0644 "$COMPILED/OSMates.icns" "$COMPILED/Assets.car" "$NEW/Contents/Resources/"
    # Nested code is signed before the bundle that seals it.
    codesign "${SIGNING[@]}" --identifier com.osmates.agent.capture "$NEW/Contents/MacOS/osmates-capture"
    codesign "${SIGNING[@]}" "$NEW"
    rm -rf "$BUNDLE"
    mv "$NEW" "$BUNDLE"
    rm -rf "$SIGNED/new"
    printf '%s' "$INPUTS" >"$SIGNED/inputs"
fi

PACKAGE="$SIGNED/package"
SUPPORT="$PACKAGE/root/Library/Application Support/OSMates"
rm -rf "$PACKAGE"
mkdir -p "$SUPPORT" "$PACKAGE/root/Library/LaunchDaemons" "$PACKAGE/root/Library/LaunchAgents" "$PACKAGE/scripts"
ditto "$BUNDLE" "$SUPPORT/OSMates Agent.app"
install -m 0644 "$CRATE/macos/com.osmates.agent.plist" "$PACKAGE/root/Library/LaunchDaemons/"
install -m 0644 "$CRATE/macos/com.osmates.agent.session.plist" "$PACKAGE/root/Library/LaunchAgents/"
install -m 0755 "$CRATE/macos/postinstall" "$PACKAGE/scripts/"
# `make release` names its Developer ID Installer identity; other builds leave the package unsigned (ADR-0083).
INSTALLER=()
if [[ -n "${OSMATES_INSTALLER_IDENTITY:-}" ]]; then
    INSTALLER=(--sign "$OSMATES_INSTALLER_IDENTITY" --timestamp)
fi
mkdir -p "$(dirname "$OUTPUT")"
pkgbuild --quiet --root "$PACKAGE/root" --component-plist "$CRATE/macos/component.plist" \
    --scripts "$PACKAGE/scripts" --identifier com.osmates.agent --version "$VERSION" --install-location / \
    ${INSTALLER[@]+"${INSTALLER[@]}"} "$OUTPUT"
rm -rf "$PACKAGE"
echo "$BUNDLE/Contents/MacOS/osmates-agent"
