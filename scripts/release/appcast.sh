#!/usr/bin/env bash
set -euo pipefail

# Usage: appcast.sh fetch <folder> <version> <tag>
#        appcast.sh write <dmg> <folder> [beta]
#        appcast.sh earlier <folder> [beta]
#        appcast.sh url <folder> <version>
# fetch reads the published appcast from the branch appcast with git, records its blob, which the publish replaces only
# while the branch still has it, and lists the published GitHub releases. write adds a signed DMG and its deltas to the
# feed, names each item's files in the GitHub release that has them, the new ones under OSMATES_DOWNLOADS, the tag's,
# and signs the feed again (ADR-0083, ADR-0230). It dates the item OSMATES_RELEASE_DATE, the release commit's UTC date
# the app carries, which Pro's year of updates is checked against (ADR-0164 point 19). With OSMATES_APPCAST_DRY_RUN
# the key is a throwaway, so the published feed and disk images are checked by their lengths alone. earlier prints the
# release before on the channel and url its disk image's address, which the notes link (ADR-0094).

DOWNLOADS="${OSMATES_DOWNLOADS:-}"
RELEASE_DATE="${OSMATES_RELEASE_DATE:-}"
DRY_RUN="${OSMATES_APPCAST_DRY_RUN:-}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# The remote with the branch appcast; another is a test's.
REMOTE="${OSMATES_APPCAST_REMOTE:-origin}"
ACCOUNT=osmates
NAMESPACE='local-name()'
# Sparkle's tools get the key on standard input; curl and the rest never see it in their environment.
SPARKLE_KEY="${SPARKLE_PRIVATE_KEY:-}"
unset SPARKLE_PRIVATE_KEY

die() {
    echo "error: $*" >&2
    exit 1
}

# shellcheck source=scripts/release/github.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/github.sh"

usage() {
    echo "usage: $0 fetch <folder> <version> <tag> | write <dmg> <folder> [beta] | earlier <folder> [beta]" \
        "| url <folder> <version>" >&2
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

fetch() {
    local folder="$1" version="$2" tag="$3" blob published
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$version is not three integers"
    mkdir -p "$folder"
    rm -f "$folder/appcast.xml" "$folder/appcast.blob" "$folder/releases.json"
    git -C "$ROOT" fetch --quiet "$REMOTE" "refs/heads/$FEED_BRANCH" ||
        die "cannot fetch the branch $FEED_BRANCH of $REMOTE, which holds the published appcast"
    blob="$(git -C "$ROOT" rev-parse --verify --quiet "FETCH_HEAD:appcast.xml")" ||
        die "the branch $FEED_BRANCH has no appcast.xml"
    git -C "$ROOT" cat-file blob "$blob" >"$folder/appcast.xml"
    echo "$blob" >"$folder/appcast.blob"
    published_releases >"$folder/releases.json"
    if jq -e --arg tag "$tag" 'any(.[]; .tag_name == $tag)' "$folder/releases.json" >/dev/null; then
        die "a published release has $tag: set a new MARKETING_VERSION"
    fi
    if jq -e --arg name "OSMates-$version.dmg" 'any(.[].assets[]; .name == $name)' "$folder/releases.json" >/dev/null
    then
        die "a published GitHub release has OSMates-$version.dmg: set a new MARKETING_VERSION"
    fi
    published="$(versions_in "$folder/appcast.xml" | newest)"
    if [[ -n "$published" && "$(printf '%s\n%s\n' "$published" "$version" | newest)" != "$version" ]] ||
        [[ "$published" == "$version" ]]; then
        die "$version is not newer than $published, the newest version in the appcast: set a new MARKETING_VERSION"
    fi
}

# holder <releases.json> <name>: the tag of the one published release that has the file.
holder() {
    jq -r --arg name "$2" '[.[] | select(any(.assets[]; .name == $name)) | .tag_name]
        | if length == 1 then .[0] else empty end' "$1"
}

url() {
    local folder="$1" name="OSMates-$2.dmg" tag
    tag="$(holder "$folder/releases.json" "$name")"
    [[ -n "$tag" ]] || die "no single published GitHub release has $name"
    echo "$(downloads_of "$tag")$name"
}

# Sparkle makes deltas only from archives in the folder. Each disk image comes from its item's enclosure, wherever that
# is; its length and, but in a dry run, its EdDSA signature show it is the file the item describes.
download_previous() {
    local folder="$1" url name length signature
    while IFS= read -r url; do
        name="${url##*/}"
        [[ "$url" == https://* && "$name" =~ ^OSMates-[0-9]+\.[0-9]+\.[0-9]+\.dmg$ ]] ||
            die "the appcast names $url, which is not an https URL of a disk image"
        if [[ ! -f "$folder/$name" ]]; then
            echo "Downloading $name for Sparkle's deltas."
            curl --fail --silent --show-error --location --proto =https --proto-redir =https --retry 3 \
                --retry-all-errors --max-time 1800 --output "$folder/$name.download" "$url" ||
                die "cannot download $url"
            mv "$folder/$name.download" "$folder/$name"
        fi
        length="$(xpath "string(//item/enclosure[@url='$url']/@length)" "$folder/appcast.xml")"
        [[ "$(stat -f %z "$folder/$name")" == "$length" ]] ||
            die "$name from $url has $(stat -f %z "$folder/$name") bytes, not the $length its item names"
        [[ -z "$DRY_RUN" ]] || continue
        signature="$(xpath "string(//item/enclosure[@url='$url']/@*[$NAMESPACE='edSignature'])" "$folder/appcast.xml")"
        with_key sign_update --verify "$folder/$name" "$signature" >/dev/null 2>&1 ||
            die "$name from $url does not match its EdDSA signature in the appcast"
    done < <(xpath "//item/enclosure/@url" "$folder/appcast.xml" | sed -n 's/^ *url="\(.*\)"$/\1/p')
}

# Every enclosure's address, the items' and their deltas', one a line.
enclosures() {
    xpath "//enclosure/@url" "$1" | sed -n 's/^ *url="\(.*\)"$/\1/p'
}

# generate_appcast names every disk image in its folder, and so every item, under its one prefix. Each file is in its
# own GitHub release: the new release's under OSMATES_DOWNLOADS, every other in the published release that has it.
point_at_releases() {
    local feed="$1" releases="$2" version="$3" url name tag map
    map="$(mktemp)"
    while IFS= read -r url; do
        name="${url##*/}"
        if [[ "$name" == "OSMates-$version.dmg" || "$name" == "OSMates$version-"*.delta ]]; then
            printf '%s\t%s\n' "$url" "$DOWNLOADS$name" >>"$map"
        else
            tag="$(holder "$releases" "$name")"
            [[ -n "$tag" ]] || die "the appcast names $name, which no single published GitHub release has"
            printf '%s\t%s\n' "$url" "$(downloads_of "$tag")$name" >>"$map"
        fi
    done < <(enclosures "$feed")
    awk -v map="$map" '
        BEGIN {
            while ((getline line < map) > 0) {
                split(line, pair, "\t")
                to[pair[1]] = pair[2]
            }
        }
        {
            rest = $0
            out = ""
            while (match(rest, /<enclosure [^>]*url="[^"]*"/)) {
                tag = substr(rest, RSTART, RLENGTH)
                at = index(tag, "url=\"")
                address = substr(tag, at + 5, length(tag) - at - 5)
                if (address in to) tag = substr(tag, 1, at + 4) to[address] "\""
                out = out substr(rest, 1, RSTART - 1) tag
                rest = substr(rest, RSTART + RLENGTH)
            }
            print out rest
        }' "$feed" >"$feed.edited"
    mv "$feed.edited" "$feed"
    rm -f "$map"
}

# One generate_appcast or sign_update with the key: on standard input from the environment, or from the keychain.
with_key() {
    local tool="$1"
    shift
    if [[ -n "$SPARKLE_KEY" ]]; then
        printf '%s\n' "$SPARKLE_KEY" | "$SPARKLE_BIN/$tool" --ed-key-file - "$@"
    else
        "$SPARKLE_BIN/$tool" --account "$ACCOUNT" "$@"
    fi
}

write() {
    local dmg="$1" folder="$2" channel="${3:-}"
    [[ -z "$channel" || "$channel" == beta ]] || usage
    [[ "$DOWNLOADS" == */ ]] || die "set OSMATES_DOWNLOADS to the URL the appcast names its files under, ending in /"
    [[ "$RELEASE_DATE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
        die "set OSMATES_RELEASE_DATE to the release commit's date in UTC, such as 2026-11-10T08:30:00Z"
    [[ -x "${SPARKLE_BIN:-}/generate_appcast" ]] || die "SPARKLE_BIN names no folder with Sparkle's generate_appcast"
    local name version other_channel_newest feed="$folder/appcast.xml" releases="$folder/releases.json"
    name="$(basename "$dmg")"
    [[ "$name" =~ ^OSMates-([0-9]+\.[0-9]+\.[0-9]+)\.dmg$ ]] || die "$name is not OSMates-<version>.dmg"
    version="${BASH_REMATCH[1]}"
    [[ -f "$feed" && -f "$releases" ]] || die "$folder has no fetched appcast: run appcast.sh fetch first"
    if [[ -z "$DRY_RUN" ]]; then
        with_key sign_update --verify "$feed" >/dev/null 2>&1 ||
            die "$feed, from the branch $FEED_BRANCH, does not verify with Sparkle's key"
    fi
    download_previous "$folder"
    if [[ -n "$channel" ]]; then
        other_channel_newest="$(versions_in_channel "$feed" "" | newest)"
    else
        other_channel_newest="$(versions_in_channel "$feed" beta | newest)"
    fi
    FETCHED="$(mktemp)"
    cp "$feed" "$FETCHED"
    cp "$dmg" "$folder/$name"
    # generate_appcast dates a new item by its file's creation, which an earlier modification date moves back.
    TZ=UTC0 touch -t "$(TZ=UTC0 date -j -f %Y-%m-%dT%H:%M:%SZ "$RELEASE_DATE" +%Y%m%d%H%M.%S)" "$folder/$name"
    with_key generate_appcast --download-url-prefix "$DOWNLOADS" --embed-release-notes \
        ${channel:+--channel "$channel"} "$folder"
    point_at_releases "$feed" "$releases" "$version"
    with_key sign_update "$feed" >/dev/null
    check "$feed" "$version" "$channel" "$folder" "$other_channel_newest"
    rm -f "$FETCHED"
}

# fetched <name> <attribute>: the attribute of the enclosure the fetched feed names the file by.
fetched() {
    local named="substring(@url, string-length(@url) - string-length('/$1') + 1) = '/$1'"
    xpath "string(//enclosure[$named]/@*[$NAMESPACE='$2'])" "$FETCHED"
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

# What generate_appcast promises, checked on its output, and every file in its own release.
check() {
    local feed="$1" version="$2" channel="$3" folder="$4" other="$5"
    local item="//item[*[$NAMESPACE='version']='$version']" dmg="$folder/OSMates-$version.dmg"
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
    local floor
    floor="$(sed -n 's/^MACOSX_DEPLOYMENT_TARGET *= *//p' "$ROOT/Configs/Shared.xcconfig" | head -1)"
    [[ "$field" == "$floor" ]] || die "$version's minimum system version is $field, not $floor"
    field="$(xpath "string($item/*[$NAMESPACE='channel'])" "$feed")"
    [[ "$field" == "$channel" ]] || die "$version is on the channel '$field', not '$channel'"
    field="$(xpath "string($item/pubDate)" "$feed")"
    [[ "$(LC_ALL=C TZ=UTC0 date -j -f '%a, %d %b %Y %H:%M:%S %z' "$field" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" == "$RELEASE_DATE" ]] ||
        die "$version's date is '$field', not the release commit's $RELEASE_DATE"
    [[ "$(versions_in_channel "$feed" "$channel" | newest)" == "$version" ]] ||
        die "$version is not the newest item of its channel"
    if [[ -n "$other" ]]; then
        local kept="beta"
        [[ -n "$channel" ]] && kept=""
        grep -qx "$other" <<<"$(versions_in_channel "$feed" "$kept")" ||
            die "the appcast lost $other, the newest item of the other channel"
    fi
    local url name length
    while IFS= read -r url; do
        name="${url##*/}"
        length="$(xpath "string(//enclosure[@url='$url']/@length)" "$feed")"
        if [[ "$url" == "$DOWNLOADS"* ]]; then
            [[ "$name" == "OSMates-$version.dmg" || "$name" == "OSMates$version-"*.delta ]] ||
                die "the appcast names $url in this release, which has no such file"
            [[ "$(stat -f %z "$folder/$name" 2>/dev/null)" == "$length" ]] ||
                die "$url's length is $length, not the size of $folder/$name"
        else
            [[ "$url" == "$(downloads_of "$(holder "$folder/releases.json" "$name")")$name" ]] ||
                die "the appcast names $url, outside the GitHub release that has $name"
            # generate_appcast makes an earlier release's deltas again; they must be the published bytes.
            [[ "$length" == "$(fetched "$name" length)" ]] ||
                die "the appcast gives $name $length bytes, and the published feed $(fetched "$name" length)"
            if [[ -z "$DRY_RUN" ]]; then
                [[ "$(xpath "string(//enclosure[@url='$url']/@*[$NAMESPACE='edSignature'])" "$feed")" == \
                    "$(fetched "$name" edSignature)" ]] ||
                    die "the appcast signs $name otherwise than the published feed: its bytes changed"
            fi
            answers "$url" "$length" || die "$url does not answer with its $length bytes"
        fi
    done < <(enclosures "$feed")
    [[ "$(grep -o '<!-- sparkle-signatures:' "$feed" | wc -l | tr -d ' ')" == 1 ]] ||
        die "the appcast has no single signature"
    with_key sign_update --verify "$feed" >/dev/null || die "the appcast's signature does not verify"
    echo "The appcast has $version$([[ -n "$channel" ]] && echo " on the $channel channel"), signed."
}

[[ $# -ge 1 ]] || usage
case "$1" in
fetch)
    [[ $# -eq 4 ]] || usage
    fetch "$2" "$3" "$4"
    ;;
write)
    [[ $# -eq 3 || $# -eq 4 ]] || usage
    write "$2" "$3" "${4:-}"
    ;;
earlier)
    [[ $# -eq 2 || ($# -eq 3 && "$3" == beta) ]] || usage
    earlier "$2" "${3:-}"
    ;;
url)
    [[ $# -eq 3 ]] || usage
    url "$2" "$3"
    ;;
*) usage ;;
esac
