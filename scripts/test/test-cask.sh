#!/usr/bin/env bash
set -euo pipefail

# Checks cask.sh write without Homebrew: a render of a small fake disk image has its version and checksum and no
# placeholder, Ruby takes it, its disk image is the one in its GitHub release and its livecheck every build's feed, and
# its zap never names Application Support (ADR-0127 point 11, ADR-0230).

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CASK="$SCRIPTS/../release/cask.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
unset OSMATES_CASK_DOWNLOADS OSMATES_DOWNLOADS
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

# The disk image is the release's on GitHub, whose tag a release of the default channel names v<version>, and the
# livecheck reads every build's feed, the app's SUFeedURL; release.sh's downloads change neither.
grep -qF '"$CASK" write "$DMG" "$OUT"' "$SCRIPTS/../release/release.sh" || fail "release.sh does not write the cask"
grep -qxF '  url "https://github.com/osmates/osmates/releases/download/v#{version}/OSMates-#{version}.dmg"' "$RENDERED" ||
    fail "the disk image is not the one in its GitHub release: $(grep '^  url' "$RENDERED")"
feed="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$SCRIPTS/../../OSMates/Info.plist")"
grep -qx "    url \"$feed\"" "$RENDERED" ||
    fail "livecheck does not read the app's feed, $feed: $(grep -A1 'livecheck do' "$RENDERED")"
OSMATES_DOWNLOADS=https://elsewhere.example.test/ "$CASK" write "$DMG" "$WORK/elsewhere" >/dev/null
cmp -s "$RENDERED" "$WORK/elsewhere/osmates.rb" || fail "OSMATES_DOWNLOADS changes the cask"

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

# The release install test downloads the disk image from a folder of its machine.
OSMATES_CASK_DOWNLOADS="file:///Users/someone/Downloads/" "$CASK" write "$DMG" "$WORK/local" >/dev/null
grep -qxF '  url "file:///Users/someone/Downloads/OSMates-#{version}.dmg"' "$WORK/local/osmates.rb" ||
    fail "OSMATES_CASK_DOWNLOADS does not set the disk image's folder"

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
refuses "does not end with /" env OSMATES_CASK_DOWNLOADS=file:///tmp "$CASK" write "$DMG" "$WORK/bad"
refuses "usage" "$CASK" write "$DMG"

if [[ $failures -gt 0 ]]; then
    exit 1
fi
echo "cask.sh write: all cases passed."
