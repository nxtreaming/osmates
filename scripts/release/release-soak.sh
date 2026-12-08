#!/usr/bin/env bash
set -euo pipefail

# Usage: scripts/release/release-soak.sh [--app <OSMates.app>] [--only <phases>]
#        scripts/release/release-soak.sh record <run folder>
# The release soak of Windows on the engine (ADR-0118): checks this Mac, then runs `make windows-base` and `make soak`,
# about 4 to 6 hours on an M4 Pro, and the displays phase, which also makes a Linux desktop on each engine from the
# catalog over the network (ADR-0245). A laptop keeps its lid open and its adapter in. A second run of the same commit,
# phases and app in the same boot of the Mac goes on where the first was cut. --only, or OSMATES_SOAK_ONLY, picks
# phases. With --app it soaks an installed release, whose version is this tree's, from the repository at that
# release's tag; its record documents the chip and gates nothing. `record` copies a passed, full record of a clean tree
# to docs/soak/<version>/<chip>-macos-<major>.json, of the macOS whose SDK the release builds with (ADR-0221), for the
# pull request of a release of the default channel; a beta is not soaked (ADR-0118 point 17).
# Needs macOS 26.4 or later on Apple silicon, 16 GiB of memory, 60 GB free beside a base and about 50 GB more for the
# base's install, Xcode 27.1 or later, which runs on macOS 26.6 or later, autoconf, automake and libtool, and
# OSMATES_WINDOWS_ISO.

# release.sh's CODE_INPUTS, die and ROOT.
# shellcheck source=scripts/release/release.sh
source "$(dirname "${BASH_SOURCE[0]}")/release.sh"

marketing_version() {
    sed -n 's/^MARKETING_VERSION *= *//p' "$ROOT/Configs/Shared.xcconfig" | head -1
}

field() {
    plutil -extract "$2" raw -o - "$1" 2>/dev/null
}

record() {
    local run="$1" file version chip system target
    file="$run/record.json"
    [[ -f "$file" ]] || die "$file is missing: the soak writes it when it ends"
    version="$(marketing_version)"
    [[ "$(field "$file" result)" == passed ]] || die "the soak did not pass: see $run/report.json"
    [[ "$(field "$file" partial)" == false ]] || die "the soak ran some phases only (OSMATES_SOAK_ONLY)"
    [[ "$(field "$file" clean)" == true ]] || die "the soaked tree had changes in its code"
    [[ "$(field "$file" version)" == "$version" ]] ||
        die "the record is of OSMates $(field "$file" version), and MARKETING_VERSION is $version"
    chip="$(field "$file" chipSlug)" || die "the record names no chip"
    [[ "$chip" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || die "the record's chip $chip is no file name"
    system="$(field "$file" macOS)" || die "the record names no macOS"
    [[ "${system%%.*}" =~ ^[0-9]+$ ]] || die "the record's macOS $system has no major version"
    target="$ROOT/docs/soak/$version/$chip-macos-${system%%.*}.json"
    mkdir -p "$(dirname "$target")"
    cp "$file" "$target"
    echo "${target#"$ROOT/"}: commit it with the release's pull request."
}

soak() {
    local app="" only="${OSMATES_SOAK_ONLY:-}" arguments=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
        --app)
            app="${2:?--app needs an OSMates.app}"
            shift 2
            ;;
        --only)
            only="${2:?--only needs phases, such as restarts-1:3,cold-boots-1:2}"
            shift 2
            ;;
        *)
            echo "usage: $0 [--app <OSMates.app>] [--only <phases>] | record <run folder>" >&2
            exit 64
            ;;
        esac
    done
    local missing=() version floor memory free xcode tool
    version="$(sw_vers -productVersion)"
    floor="$(deployment_target)"
    ! version_later "$floor" "$version" && [[ "$(uname -m)" == arm64 ]] ||
        missing+=("macOS $floor or later on Apple silicon; this is $version on $(uname -m)")
    memory="$(sysctl -n hw.memsize)"
    ((memory >= 16 << 30)) || missing+=("16 GiB of memory; this Mac has $((memory >> 30)) GiB")
    # ReleaseSoakPlan.minimumFreeBytes; vm create checks the room for a base it installs.
    free="$(df -k "$HOME/Library" | awk 'NR == 2 { print $4 }')"
    ((free >= 60000000000 / 1024)) ||
        missing+=("60 GB free beside the base; there are $((free * 1024 / 1000000000)) GB")
    xcode="$(xcodebuild -version 2>/dev/null | sed -n 's/^Xcode //p')"
    [[ "$(printf '%s\n' 27.1 "${xcode:-0}" | sort -V | head -1)" == 27.1 ]] ||
        missing+=("Xcode 27.1 or later; this has ${xcode:-none}")
    for tool in autoconf automake; do
        command -v "$tool" >/dev/null || missing+=("$tool, for libtpms: brew install autoconf automake libtool")
    done
    command -v glibtoolize >/dev/null || command -v libtoolize >/dev/null ||
        missing+=("GNU libtool, for libtpms: brew install libtool")
    [[ -n "${OSMATES_WINDOWS_ISO:-}" && -f "$OSMATES_WINDOWS_ISO" ]] ||
        missing+=("OSMATES_WINDOWS_ISO, the Windows 11 for Arm ISO the base is installed from")
    if ! git -C "$ROOT" diff --quiet HEAD -- "${CODE_INPUTS[@]}" ||
        [[ -n "$(git -C "$ROOT" ls-files --others --exclude-standard -- "${CODE_INPUTS[@]}")" ]]; then
        missing+=("a tree with no uncommitted changes in its code: a soak vouches for a commit")
    fi
    if [[ -n "$app" ]]; then
        [[ -d "$app" ]] || missing+=("$app")
        [[ "$(field "$app/Contents/Info.plist" CFBundleShortVersionString)" == "$(marketing_version)" ]] ||
            missing+=("an app of this tree's version $(marketing_version): check out the release's tag")
        arguments+=("SOAK_APP=$app")
    fi
    if [[ ${#missing[@]} -gt 0 ]]; then
        printf 'error: the release soak needs %s\n' "${missing[@]}" >&2
        exit 1
    fi
    # Bash 3.2, macOS's, takes an empty "${arguments[@]}" for an unset variable under set -u.
    make -C "$ROOT" windows-base ${arguments[@]+"${arguments[@]}"}
    local status=0 run="" folder
    OSMATES_SOAK_ONLY="$only" make -C "$ROOT" soak ${arguments[@]+"${arguments[@]}"} || status=$?
    for folder in "$ROOT"/.build/soak/*/; do
        [[ -f "$folder/record.json" && (-z "$run" || "$folder/record.json" -nt "$run/record.json") ]] &&
            run="${folder%/}"
    done
    if [[ -n "$run" ]]; then
        echo "The soak's report is $run/report.json and its record $run/record.json."
        [[ $status -ne 0 ]] || echo "To commit the record: scripts/release/release-soak.sh record $run"
    fi
    return "$status"
}

# Sourced, it only defines its steps, for a test of one of them.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    if [[ "${1:-}" == record ]]; then
        [[ $# -eq 2 ]] || {
            echo "usage: $0 record <run folder>" >&2
            exit 64
        }
        record "$2"
    else
        soak "$@"
    fi
fi
