#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   cask.sh write <dmg> <folder>        writes <folder>/osmates.rb, the Homebrew cask of the disk image
#   cask.sh check [--online] [<cask>]   brew style and brew audit --cask --strict in a throwaway tap, then livecheck
# write fills scripts/release/homebrew/osmates.rb with the version and the disk image's SHA-256; the cask downloads the
# image from its GitHub release, v<version>, and its livecheck reads every build's feed. OSMATES_CASK_DOWNLOADS puts the
# image in another folder, for the release install test. check without a cask takes the default render and runs
# livecheck against appcast-fixture.xml on 127.0.0.1, which must answer its stable 0.3.0; with --online it audits the
# cask online and runs livecheck against its own URL, which must answer its own version; a cask alone gets style and
# audit (ADR-0127 points 8, 9 and 11). release.sh writes a cask for a release of the default channel only.

HOMEBREW="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/homebrew"
TEMPLATE="$HOMEBREW/osmates.rb"
FIXTURE="$HOMEBREW/appcast-fixture.xml"
# The template's folder of the disk image and its feed.
RELEASE_FOLDER='https://github.com/osmates/osmates/releases/download/v#{version}/'
FEED=https://downloads.osmates.com/appcast.xml
FIXTURE_VERSION=0.3.0

die() {
    echo "error: $*" >&2
    exit 1
}

# release.sh names the disk image OSMates-<version>.dmg.
version_of() {
    local name
    name="$(basename "$1")"
    [[ "$name" =~ ^OSMates-([0-9]+\.[0-9]+\.[0-9]+)\.dmg$ ]] || die "$1 is not named OSMates-<version>.dmg"
    echo "${BASH_REMATCH[1]}"
}

# render <version> <sha256> <file> [<feed>]
render() {
    local folder="${OSMATES_CASK_DOWNLOADS:-}" text
    [[ -z "$folder" || "$folder" == */ ]] || die "OSMATES_CASK_DOWNLOADS, $folder, does not end with /"
    text="$(sed -e "s|@VERSION@|$1|g" -e "s|@SHA256@|$2|g" "$TEMPLATE")"
    [[ -z "$folder" ]] || text="${text//"$RELEASE_FOLDER"/$folder}"
    [[ -z "${4:-}" ]] || text="${text//"$FEED"/$4}"
    printf '%s\n' "$text" >"$3"
    if grep -qE '@[A-Z0-9_]+@' "$3"; then
        die "$3 keeps a placeholder: $(grep -oE '@[A-Z0-9_]+@' "$3" | head -1)"
    fi
}

write() {
    [[ $# -eq 2 ]] || die "usage: $0 write <dmg> <folder>"
    local dmg="$1" folder="$2" version sha
    [[ -f "$dmg" ]] || die "$dmg is missing"
    version="$(version_of "$dmg")"
    sha="$(shasum -a 256 "$dmg" | cut -d ' ' -f 1)"
    mkdir -p "$folder"
    render "$version" "$sha" "$folder/osmates.rb"
    echo "$folder/osmates.rb"
}

# The version the cask's livecheck answers, from brew livecheck --json.
latest() {
    brew livecheck --cask --json "$1" | jq -r '.[0].version.latest // empty'
}

check() {
    local online=false cask=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
        --online) online=true ;;
        -*) die "usage: $0 check [--online] [<cask>]" ;;
        *) cask="$1" ;;
        esac
        shift
    done
    [[ "$online" == false || -n "$cask" ]] || die "check --online needs the cask to check"
    command -v brew >/dev/null || die "brew is not on the PATH: the cask's checks need Homebrew (https://brew.sh)"
    command -v jq >/dev/null || die "jq is not on the PATH"
    export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_INSTALL_CLEANUP=1

    WORK="$(mktemp -d)"
    TAP="osmates/check-$(od -An -N4 -tx4 /dev/urandom | tr -d ' \n')"
    SERVER=""
    trap 'cleanup' EXIT
    brew tap-new --no-git "$TAP" >/dev/null
    # Homebrew loads no cask from a tap it does not trust.
    brew trust --tap "$TAP" >/dev/null
    local casks name="$TAP/osmates"
    casks="$(brew --repository "$TAP")/Casks"
    mkdir -p "$casks"

    if [[ -n "$cask" ]]; then
        [[ -f "$cask" ]] || die "$cask is missing"
        cp "$cask" "$casks/osmates.rb"
    else
        render "$FIXTURE_VERSION" "$(shasum -a 256 "$FIXTURE" | cut -d ' ' -f 1)" "$casks/osmates.rb"
    fi
    brew style --cask "$name"
    if [[ "$online" == true ]]; then
        brew audit --cask --strict --online "$name"
        local version answer
        version="$(sed -n 's/^  version "\(.*\)"$/\1/p' "$casks/osmates.rb")"
        answer="$(latest "$name")"
        [[ "$answer" == "$version" ]] || die "livecheck answered '$answer' for $cask, not $version"
        echo "livecheck: $version"
        return
    fi
    brew audit --cask --strict "$name"
    [[ -z "$cask" ]] || return 0

    # The fixture on 127.0.0.1, where the default channel's newest is older than a beta.
    mkdir -p "$WORK/feed"
    cp "$FIXTURE" "$WORK/feed/appcast.xml"
    python3 -I -u -m http.server --bind 127.0.0.1 --directory "$WORK/feed" 0 >"$WORK/server.log" 2>&1 &
    SERVER=$!
    local port="" attempt
    for attempt in $(seq 50); do
        port="$(sed -n 's/.* port \([0-9]*\) .*/\1/p' "$WORK/server.log" | head -1)"
        [[ -z "$port" ]] || break
        sleep 0.1
    done
    [[ -n "$port" ]] || die "the fixture's server did not start: $(cat "$WORK/server.log")"
    render "$FIXTURE_VERSION" "$(shasum -a 256 "$FIXTURE" | cut -d ' ' -f 1)" "$casks/osmates.rb" \
        "http://127.0.0.1:$port/appcast.xml"
    local answer
    answer="$(latest "$name")"
    [[ "$answer" == "$FIXTURE_VERSION" ]] || die "livecheck answered '$answer' for the fixture, not $FIXTURE_VERSION"
    echo "livecheck: $FIXTURE_VERSION from the fixture, past its newer beta"
}

cleanup() {
    if [[ -n "${SERVER:-}" ]]; then
        kill "$SERVER" 2>/dev/null || true
        wait "$SERVER" 2>/dev/null || true
    fi
    if [[ -n "${TAP:-}" ]]; then
        brew untrust --tap "$TAP" >/dev/null 2>&1 || true
        brew untap --force "$TAP" >/dev/null 2>&1 || true
    fi
    [[ -z "${WORK:-}" ]] || rm -rf "$WORK"
}

case "${1:-}" in
write)
    shift
    write "$@"
    ;;
check)
    shift
    check "$@"
    ;;
*)
    echo "usage: $0 write <dmg> <folder> | check [--online] [<cask>]" >&2
    exit 64
    ;;
esac
