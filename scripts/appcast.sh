#!/usr/bin/env bash
set -euo pipefail

# Usage: appcast.sh fetch <folder> <version>
#        appcast.sh write <dmg> <folder> [beta]
#        appcast.sh published <folder> <version> [beta]
#        appcast.sh earlier <folder> [beta]
# Fetches the published appcast, then adds a signed DMG and its deltas to it (ADR-0083). published prints whether a
# release tag's version is out, for the release workflow (ADR-0092). earlier prints the release before on the channel,
# from the fetched appcast, which the notes link (ADR-0094).

DOWNLOADS="${OSMATES_DOWNLOADS:-https://downloads.osmates.com/}"
ACCOUNT=osmates
NAMESPACE='local-name()'

die() {
    echo "error: $*" >&2
    exit 1
}

usage() {
    echo "usage: $0 fetch <folder> <version> | write <dmg> <folder> [beta] | published <folder> <version> [beta] |" \
        "earlier <folder> [beta]" >&2
    exit 64
}

# xmllint prints one result per line.
xpath() {
    xmllint --xpath "$1" "$2" 2>/dev/null || true
}

versions_in() {
    xpath "//item/*[$NAMESPACE='version']/text()" "$1"
}

newest() {
    sort -t . -k 1,1n -k 2,2n -k 3,3n | tail -1
}

# Whether the downloads server has <name>, which `curl <options>` then writes where they say. A file URL has no HTTP
# status, and curl's 37 is a file it could not read.
served() {
    local name="$1" status=0 http
    shift
    http="$(curl -sS --location -w '%{http_code}' "$@" "$DOWNLOADS$name")" || status=$?
    if [[ $status -eq 0 && ($http == 200 || $http == 000) ]]; then
        return 0
    elif [[ $http == 404 || $status -eq 37 ]]; then
        return 1
    fi
    die "could not reach $DOWNLOADS$name: curl exited $status with HTTP $http"
}

fetch() {
    local folder="$1" version="$2"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$version is not three integers"
    if served "OSMates-$version.dmg" --head -o /dev/null; then
        die "${DOWNLOADS}OSMates-$version.dmg is published already: set a new MARKETING_VERSION"
    fi
    mkdir -p "$folder"
    rm -f "$folder/appcast.xml"
    if ! served appcast.xml -o "$folder/appcast.download"; then
        rm -f "$folder/appcast.download"
        # A missing feed is also a domain or a bucket that is not set up, whose release would replace the real one.
        [[ "${FIRST_RELEASE:-}" == 1 ]] ||
            die "${DOWNLOADS}appcast.xml is missing: set FIRST_RELEASE=1 if $version is the first release"
        echo "No appcast at ${DOWNLOADS}appcast.xml: $version is the first release."
        return
    fi
    mv "$folder/appcast.download" "$folder/appcast.xml"
    [[ "${FIRST_RELEASE:-}" != 1 ]] || die "FIRST_RELEASE is set, and ${DOWNLOADS}appcast.xml has releases"
    local published
    published="$(versions_in "$folder/appcast.xml" | newest)"
    if [[ -n "$published" && "$(printf '%s\n%s\n' "$published" "$version" | newest)" != "$version" ]] ||
        [[ "$published" == "$version" ]]; then
        die "$version is not newer than $published, the newest version in the appcast: set a new MARKETING_VERSION"
    fi
}

# true when <version>'s DMG is on the downloads server and the appcast's newest item is <version> on <channel>, false
# when the DMG isn't there. Anything else stops: a publish cut off before its appcast, a version published on the other
# channel, or an older release.
published() {
    local folder="$1" version="$2" channel="$3"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$version is not three integers"
    if ! served "OSMates-$version.dmg" --head -o /dev/null; then
        echo false
        return
    fi
    mkdir -p "$folder"
    local feed="$folder/appcast.xml" item="//item[*[$NAMESPACE='version']='$version']" field newest
    served appcast.xml -o "$feed" ||
        die "${DOWNLOADS}OSMates-$version.dmg is published, and ${DOWNLOADS}appcast.xml is missing"
    [[ "$(xpath "count($item)" "$feed")" == 1 ]] ||
        die "${DOWNLOADS}OSMates-$version.dmg is published, and the appcast has no single item for $version:" \
            "a publish that stopped before its appcast spends the version, so set a new MARKETING_VERSION"
    field="$(xpath "string($item/*[$NAMESPACE='channel'])" "$feed")"
    [[ "$field" == "$channel" ]] ||
        die "$version is published on the channel '$field', not '$channel': a version is published once"
    newest="$(versions_in "$feed" | newest)"
    [[ "$newest" == "$version" ]] || die "$version is published, and the appcast's newest version is $newest"
    echo true
}

# Sparkle makes deltas only from archives in the folder; the feed's enclosures are on the downloads server.
download_previous() {
    local folder="$1" url name signature
    while IFS= read -r url; do
        name="${url#"$DOWNLOADS"}"
        [[ "$url" == "$DOWNLOADS"* && "$name" =~ ^OSMates-[0-9]+\.[0-9]+\.[0-9]+\.dmg$ ]] ||
            die "the appcast names $url, which is not a DMG of $DOWNLOADS"
        if [[ ! -f "$folder/$name" ]]; then
            echo "Downloading $name for Sparkle's deltas."
            curl -fsS --location -o "$folder/$name.download" "$url"
            mv "$folder/$name.download" "$folder/$name"
        fi
        signature="$(xpath "string(//item/enclosure[@url='$url']/@*[$NAMESPACE='edSignature'])" "$folder/appcast.xml")"
        with_key sign_update --verify "$folder/$name" "$signature" >/dev/null 2>&1 ||
            die "$name from $DOWNLOADS does not match its EdDSA signature in the appcast"
    done < <(xpath "//item/enclosure/@url" "$folder/appcast.xml" | sed -n 's/^ *url="\(.*\)"$/\1/p')
}

# One generate_appcast or sign_update with the key: on standard input from the environment, or from the keychain.
with_key() {
    local tool="$1"
    shift
    if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
        printf '%s\n' "$SPARKLE_PRIVATE_KEY" | "$SPARKLE_BIN/$tool" --ed-key-file - "$@"
    else
        "$SPARKLE_BIN/$tool" --account "$ACCOUNT" "$@"
    fi
}

write() {
    local dmg="$1" folder="$2" channel="${3:-}"
    [[ -z "$channel" || "$channel" == beta ]] || usage
    [[ -x "${SPARKLE_BIN:-}/generate_appcast" ]] || die "SPARKLE_BIN names no folder with Sparkle's generate_appcast"
    local name version other_channel_newest="" feed="$folder/appcast.xml"
    name="$(basename "$dmg")"
    [[ "$name" =~ ^OSMates-([0-9]+\.[0-9]+\.[0-9]+)\.dmg$ ]] || die "$name is not OSMates-<version>.dmg"
    version="${BASH_REMATCH[1]}"
    mkdir -p "$folder"
    if [[ -f "$feed" ]]; then
        with_key sign_update --verify "$feed" >/dev/null 2>&1 ||
            die "$feed, from $DOWNLOADS, does not verify with Sparkle's key for the account $ACCOUNT"
        download_previous "$folder"
        if [[ -n "$channel" ]]; then
            other_channel_newest="$(versions_in_channel "$feed" "" | newest)"
        else
            other_channel_newest="$(versions_in_channel "$feed" beta | newest)"
        fi
    fi
    cp "$dmg" "$folder/$name"
    with_key generate_appcast --download-url-prefix "$DOWNLOADS" --embed-release-notes \
        ${channel:+--channel "$channel"} "$folder"
    check "$feed" "$version" "$channel" "$folder/$name" "$other_channel_newest"
}

# The versions on a channel; "" is the default channel, whose items have no sparkle:channel.
versions_in_channel() {
    if [[ -z "$2" ]]; then
        xpath "//item[not(*[$NAMESPACE='channel'])]/*[$NAMESPACE='version']/text()" "$1"
    else
        xpath "//item[*[$NAMESPACE='channel']='$2']/*[$NAMESPACE='version']/text()" "$1"
    fi
}

# The newest item without a channel, or for beta the newest item, since a beta build also takes the default channel's;
# nothing without a feed, as for the first release.
earlier() {
    local feed="$1/appcast.xml" channel="$2"
    [[ -f "$feed" ]] || return 0
    if [[ "$channel" == beta ]]; then
        versions_in "$feed" | newest
    else
        versions_in_channel "$feed" "" | newest
    fi
}

# What generate_appcast promises, checked on its output.
check() {
    local feed="$1" version="$2" channel="$3" dmg="$4" other="$5"
    local item="//item[*[$NAMESPACE='version']='$version']"
    [[ "$(xpath "count($item)" "$feed")" == 1 ]] || die "the appcast has no single item for $version"
    local field
    field="$(xpath "string($item/enclosure/@url)" "$feed")"
    [[ "$field" == "${DOWNLOADS}OSMates-$version.dmg" ]] || die "$version's enclosure is $field"
    field="$(xpath "string($item/enclosure/@length)" "$feed")"
    [[ "$field" == "$(stat -f %z "$dmg")" ]] || die "$version's length is $field, not the DMG's size"
    field="$(xpath "string($item/enclosure/@*[$NAMESPACE='edSignature'])" "$feed")"
    [[ -n "$field" ]] || die "$version has no EdDSA signature: the app's SUPublicEDKey does not match the private key"
    field="$(xpath "string($item/*[$NAMESPACE='shortVersionString'])" "$feed")"
    [[ "$field" == "$version" ]] || die "$version's short version is $field"
    field="$(xpath "string($item/*[$NAMESPACE='minimumSystemVersion'])" "$feed")"
    [[ "$field" == 27.0 ]] || die "$version's minimum system version is $field, not 27.0"
    field="$(xpath "string($item/*[$NAMESPACE='channel'])" "$feed")"
    [[ "$field" == "$channel" ]] || die "$version is on the channel '$field', not '$channel'"
    [[ "$(versions_in_channel "$feed" "$channel" | newest)" == "$version" ]] ||
        die "$version is not the newest item of its channel"
    if [[ -n "$other" ]]; then
        local kept="beta"
        [[ -n "$channel" ]] && kept=""
        versions_in_channel "$feed" "$kept" | grep -qx "$other" ||
            die "the appcast lost $other, the newest item of the other channel"
    fi
    with_key sign_update --verify "$feed" >/dev/null || die "the appcast's signature does not verify"
    echo "The appcast has $version$([[ -n "$channel" ]] && echo " on the $channel channel"), signed."
}

[[ $# -ge 1 ]] || usage
case "$1" in
fetch)
    [[ $# -eq 3 ]] || usage
    fetch "$2" "$3"
    ;;
write)
    [[ $# -eq 3 || $# -eq 4 ]] || usage
    write "$2" "$3" "${4:-}"
    ;;
published)
    [[ $# -eq 3 || ($# -eq 4 && "$4" == beta) ]] || usage
    published "$2" "$3" "${4:-}"
    ;;
earlier)
    [[ $# -eq 2 || ($# -eq 3 && "$3" == beta) ]] || usage
    earlier "$2" "${3:-}"
    ;;
*) usage ;;
esac
