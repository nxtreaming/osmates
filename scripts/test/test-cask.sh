#!/usr/bin/env bash
set -euo pipefail

# Checks cask.sh write without Homebrew: a render of a small fake disk image has its version and checksum and no
# placeholder, Ruby takes it, its URLs are the appcast and the disk image under the downloads release.sh passes, and
# its zap never names Application Support (ADR-0127 point 11, ADR-0216).

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CASK="$SCRIPTS/../release/cask.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
unset OSMATES_DOWNLOADS
failures=0

fail() {
    echo "FAIL: $*"
    failures=$((failures + 1))
}

mkdir -p "$WORK/image"
DMG="$WORK/image/OSMates-1.2.3.dmg"
head -c 4096 /dev/urandom >"$DMG"
SHA="$(shasum -a 256 "$DMG" | cut -d ' ' -f 1)"
"$CASK" write "$DMG" "$WORK/out" >/dev/null
RENDERED="$WORK/out/osmates.rb"

grep -qx '  version "1.2.3"' "$RENDERED" || fail "no version 1.2.3: $(grep version "$RENDERED")"
grep -qx "  sha256 \"$SHA\"" "$RENDERED" || fail "the sha256 is not the disk image's $SHA"
if grep -qE '@[A-Z0-9_]+@' "$RENDERED"; then
    fail "a placeholder is left: $(grep -E '@[A-Z0-9_]+@' "$RENDERED")"
fi
if [[ -x /usr/bin/ruby ]]; then
    /usr/bin/ruby -c "$RENDERED" >/dev/null || fail "Ruby refuses the cask"
fi

# The disk image and the feed under the downloads release.sh passes. Every release has its feed, the app's SUFeedURL, at
# <downloads>appcast.xml, which test-release.sh checks, and cask.sh alone defaults to make release's (ADR-0216).
grep -qF 'OSMATES_DOWNLOADS="$DOWNLOADS" "$CASK" write' "$SCRIPTS/../release/release.sh" ||
    fail "release.sh does not write the cask with its downloads"
downloads="$(sed -n 's/^DOWNLOADS="\${OSMATES_DOWNLOADS:-\(.*\)}"$/\1/p' "$CASK")"
[[ -n "$downloads" ]] || fail "cask.sh has no DOWNLOADS default"
[[ "$downloads" == "$(sed -n 's/^OSMATES_DOWNLOADS *?= *//p' "$SCRIPTS/../../Makefile")" ]] ||
    fail "cask.sh's default downloads, $downloads, are not make release's"
grep -qx "    url \"${downloads}appcast.xml\"" "$RENDERED" ||
    fail "livecheck does not read ${downloads}appcast.xml: $(grep -A1 'livecheck do' "$RENDERED")"
grep -qxF "  url \"${downloads}OSMates-#{version}.dmg\"" "$RENDERED" ||
    fail "the disk image is not at ${downloads}OSMates-<version>.dmg: $(grep '^  url' "$RENDERED")"

# The cask takes the floor's major, whose minor LaunchServices checks: the DSL names no minor version (ADR-0221).
floor="$(sed -n 's/^MACOSX_DEPLOYMENT_TARGET *= *//p' "$SCRIPTS/../../Configs/Shared.xcconfig")"
case "${floor%%.*}" in
26) macos=tahoe ;;
27) macos=golden_gate ;;
*) macos="" ;;
esac
[[ -n "$macos" ]] || fail "test-cask.sh knows no Homebrew name for macOS ${floor%%.*}"
grep -qx "  depends_on macos: :$macos" "$RENDERED" ||
    fail "the cask does not depend on macOS ${floor%%.*}, :$macos: $(grep 'depends_on macos' "$RENDERED")"

# Machines, keys and the audit trail stay.
zap="$(sed -n '/zap trash:/,/\]/p' "$RENDERED")"
[[ -n "$zap" ]] || fail "the cask has no zap"
if grep -qi 'Application Support' <<<"$zap"; then
    fail "the zap names Application Support: $(grep -i 'Application Support' <<<"$zap")"
fi
if grep -qE '^ *(uninstall|uninstall_preflight|uninstall_postflight) ' "$RENDERED"; then
    fail "the cask has an uninstall stanza, which brew upgrade runs too"
fi

OSMATES_DOWNLOADS="file:///Users/someone/Downloads/" "$CASK" write "$DMG" "$WORK/local" >/dev/null
grep -qxF '  url "file:///Users/someone/Downloads/OSMates-#{version}.dmg"' "$WORK/local/osmates.rb" ||
    fail "OSMATES_DOWNLOADS does not set the disk image's URL"

# refuses <part of the error> <command...>
refuses() {
    local reason="$1" output
    shift
    if output="$("$@" 2>&1)"; then
        fail "$* was taken"
    elif [[ "$output" != *"$reason"* ]]; then
        fail "$* was refused for another reason: $output"
    fi
}

cp "$DMG" "$WORK/image/OSMates.dmg"
refuses "is not named OSMates-<version>.dmg" "$CASK" write "$WORK/image/OSMates.dmg" "$WORK/bad"
refuses "is missing" "$CASK" write "$WORK/image/OSMates-9.9.9.dmg" "$WORK/bad"
refuses "does not end with /" env OSMATES_DOWNLOADS=https://downloads.osmates.com "$CASK" write "$DMG" "$WORK/bad"
refuses "usage" "$CASK" write "$DMG"

if [[ $failures -gt 0 ]]; then
    exit 1
fi
echo "cask.sh write: all cases passed."
