#!/usr/bin/env bash
set -euo pipefail

# Checks appcast.sh against a scratch repository whose branch appcast holds the published feed, scripts/test/fakes/gh
# for the published GitHub releases and scripts/test/fakes/curl for their files (ADR-0083, ADR-0230): fetch, earlier
# and url on a fetched feed (ADR-0094), and write with Sparkle's tools as scripts/test/fakes/sparkle, adding a release
# of either channel to a feed of the other, with every item's files in its own release.

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APPCAST="$SCRIPTS/../release/appcast.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FEEDS="$WORK/feeds"
export PATH="$SCRIPTS/fakes:$PATH" FAKE_GH="$WORK/gh" FAKE_CURL_FILES="$WORK/files" OSMATES_APPCAST_REMOTE="$FEEDS"
unset OSMATES_DOWNLOADS SPARKLE_PRIVATE_KEY FAKE_SPARKLE_DROPS FAKE_SPARKLE_MINIMUM FAKE_SPARKLE_BAD
unset OSMATES_APPCAST_DRY_RUN
OLD=https://downloads.osmates.com/
RELEASES=https://github.com/osmates/osmates/releases/download
failures=0

fail() {
    echo "FAIL: $*"
    failures=$((failures + 1))
}

feeds() {
    git -c user.name=OSMates -c user.email=tests@osmates.invalid -c commit.gpgsign=false -C "$FEEDS" "$@"
}

mkdir -p "$FEEDS" "$FAKE_GH" "$FAKE_CURL_FILES"
feeds init -q -b main
feeds commit -q --allow-empty -m "No appcast yet"
echo '[]' >"$FAKE_GH/releases.json"

# publish_feed: standard input becomes appcast.xml on the branch appcast.
publish_feed() {
    feeds switch -q appcast 2>/dev/null || feeds switch -q --orphan appcast
    cat >"$FEEDS/appcast.xml"
    feeds add appcast.xml
    feeds commit -q --allow-empty -m "OSMates"
}

# releases <tag>=<file>,<file> ...: the published GitHub releases and the files they have.
releases() {
    local pair name assets='[]' all='[]'
    for pair in "$@"; do
        assets='[]'
        for name in $(tr ',' ' ' <<<"${pair#*=}"); do
            assets="$(jq -c --arg name "$name" '. + [{name: $name, size: 1, digest: "sha256:00"}]' <<<"$assets")"
        done
        all="$(jq -c --arg tag "${pair%%=*}" --argjson assets "$assets" --argjson id "$(jq length <<<"$all")" \
            '. + [{id: ($id + 1), tag_name: $tag, draft: false, assets: $assets}]' <<<"$all")"
    done
    echo "$all" >"$FAKE_GH/releases.json"
}

run() {
    env "$@" "$APPCAST" fetch "$WORK/feed" "$VERSION" "$TAG" 2>&1
}

# passes|refuses <version> <tag> [<part of the error>] [<variable>=<value> ...]
passes() {
    local output
    VERSION="$1" TAG="$2"
    shift 2
    output="$(run "$@")" || fail "fetch refused $VERSION $*: $output"
}

refuses() {
    local reason="$3" output
    VERSION="$1" TAG="$2"
    shift 3
    if output="$(run "$@")"; then
        fail "fetch took $VERSION $*"
    elif [[ "$output" != *"$reason"* ]]; then
        fail "fetch refused $VERSION $* for another reason: $output"
    fi
}

refuses 0.1.0 v0.1.0-beta.1 "cannot fetch the branch appcast"
refuses 0.1 v0.1-beta.1 "is not three integers"

publish_feed <<'EOF'
<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
    <channel>
        <title>OSMates</title>
        <item>
            <title>0.9.0</title>
            <sparkle:version>0.9.0</sparkle:version>
            <sparkle:shortVersionString>0.9.0</sparkle:shortVersionString>
            <enclosure url="https://downloads.osmates.com/OSMates-0.9.0.dmg" length="1" type="application/octet-stream"/>
        </item>
        <item>
            <title>0.2.0</title>
            <sparkle:version>0.2.0</sparkle:version>
            <sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>
            <sparkle:channel>beta</sparkle:channel>
            <enclosure url="https://downloads.osmates.com/OSMates-0.2.0.dmg" length="1" type="application/octet-stream"/>
        </item>
    </channel>
</rss>
EOF
refuses 0.9.0 v0.9.0 "is not newer than 0.9.0"
refuses 0.2.0 v0.2.0-beta.2 "is not newer than 0.9.0"
refuses 0.8.12 v0.8.12-beta.1 "is not newer than 0.9.0"
passes 0.9.1 v0.9.1-beta.1
passes 0.10.0 v0.10.0-beta.1
passes 1.0.0 v1.0.0
[[ "$(cat "$WORK/feed/appcast.blob")" == "$(feeds rev-parse appcast:appcast.xml)" ]] ||
    fail "fetch recorded $(cat "$WORK/feed/appcast.blob"), not the branch's blob $(feeds rev-parse appcast:appcast.xml)"
cmp -s "$WORK/feed/appcast.xml" "$FEEDS/appcast.xml" || fail "fetch did not keep the branch's appcast.xml"

# A version is published once: a published release with the tag or the disk image stops it, a draft does not.
releases v0.10.0-beta.1=OSMates-0.10.0.dmg
refuses 0.10.0 v0.10.0-beta.1 "a published release has v0.10.0-beta.1"
refuses 0.10.0 v0.10.0-beta.2 "a published GitHub release has OSMates-0.10.0.dmg"
jq '.[0].draft = true' "$FAKE_GH/releases.json" >"$WORK/drafts.json"
mv "$WORK/drafts.json" "$FAKE_GH/releases.json"
passes 0.10.0 v0.10.0-beta.1
[[ "$(jq length "$WORK/feed/releases.json")" == 0 ]] || fail "fetch listed a draft as published"

# finds <version or nothing> [beta]
finds() {
    local expected="$1" output
    shift
    if ! output="$("$APPCAST" earlier "$WORK/fetched" "$@" 2>&1)" || [[ "$output" != "$expected" ]]; then
        fail "earlier $* printed '$output', not '$expected'"
    fi
}

mkdir -p "$WORK/fetched"
finds ""
finds "" beta
cat >"$WORK/fetched/appcast.xml" <<'EOF'
<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
    <channel>
        <title>OSMates</title>
        <item>
            <title>0.3.0</title>
            <sparkle:version>0.3.0</sparkle:version>
            <sparkle:channel>beta</sparkle:channel>
        </item>
        <item>
            <title>0.2.0</title>
            <sparkle:version>0.2.0</sparkle:version>
        </item>
        <item>
            <title>0.1.0</title>
            <sparkle:version>0.1.0</sparkle:version>
        </item>
    </channel>
</rss>
EOF
finds 0.2.0
finds 0.3.0 beta

# url names a version's disk image in the one published release that has it.
jq -n '[{tag_name: "v0.2.0", assets: [{name: "OSMates-0.2.0.dmg"}]},
    {tag_name: "v0.3.0-beta.1", assets: [{name: "OSMates-0.3.0.dmg"}, {name: "winfsp-2.1-source.tar.gz"}]},
    {tag_name: "v0.3.0-beta.2", assets: [{name: "winfsp-2.1-source.tar.gz"}]}]' >"$WORK/fetched/releases.json"
[[ "$("$APPCAST" url "$WORK/fetched" 0.3.0)" == "$RELEASES/v0.3.0-beta.1/OSMates-0.3.0.dmg" ]] ||
    fail "url names $("$APPCAST" url "$WORK/fetched" 0.3.0)"
if output="$("$APPCAST" url "$WORK/fetched" 0.4.0 2>&1)" ||
    [[ "$output" != *"no single published GitHub release has OSMates-0.4.0.dmg"* ]]; then
    fail "url named a disk image no release has: $output"
fi

# write names the files under OSMATES_DOWNLOADS, which it needs before it looks for Sparkle.
for downloads in "" "$RELEASES/v1.0.0"; do
    if output="$(OSMATES_DOWNLOADS="$downloads" "$APPCAST" write "$WORK/OSMates-1.0.0.dmg" "$WORK/written" 2>&1)" ||
        [[ "$output" != *"set OSMATES_DOWNLOADS to the URL the appcast names its files under, ending in /"* ]]; then
        fail "write took OSMATES_DOWNLOADS '$downloads': $output"
    fi
done

# write dates the item the release commit's date, which it needs before it looks for Sparkle.
for date in "" 2026-11-10 "2026-11-10 08:30:00"; do
    if output="$(OSMATES_DOWNLOADS="$RELEASES/v1.0.0/" OSMATES_RELEASE_DATE="$date" \
        "$APPCAST" write "$WORK/OSMates-1.0.0.dmg" "$WORK/written" 2>&1)" ||
        [[ "$output" != *"set OSMATES_RELEASE_DATE to the release commit's date in UTC"* ]]; then
        fail "write took OSMATES_RELEASE_DATE '$date': $output"
    fi
done

# tag_of <version>: the tag of the release that has a version's files.
tag_of() {
    if [[ "$1" == 1.* && " $BETAS " != *" $1 "* ]]; then
        echo "v$1"
    else
        echo "v$1-beta.1"
    fi
}

# item <version> [beta]: an item of the published feed, its disk image at URL, downloads.osmates.com by default, and in
# its GitHub release; 0.2.0's has a delta from 0.1.0.
item() {
    local version="$1" folder="$FAKE_CURL_FILES/github.com/osmates/osmates/releases/download/$(tag_of "$1")"
    local url="${URL:-$OLD}OSMates-$version.dmg"
    mkdir -p "$folder" "$FAKE_CURL_FILES/downloads.osmates.com"
    echo "x$version" >"$folder/OSMates-$version.dmg"
    cp "$folder/OSMates-$version.dmg" "$FAKE_CURL_FILES/downloads.osmates.com/"
    if [[ "$version" == 0.2.0 ]]; then
        ASSETS+=("$(tag_of "$version")=OSMates-$version.dmg,OSMates0.2.0-0.1.0.delta")
    else
        ASSETS+=("$(tag_of "$version")=OSMates-$version.dmg")
    fi
    cat <<EOF
        <item>
            <title>$version</title>
            <sparkle:version>$version</sparkle:version>
            <sparkle:shortVersionString>$version</sparkle:shortVersionString>
            ${2:+<sparkle:channel>$2</sparkle:channel>}
            <enclosure url="$url" length="$(stat -f %z "$folder/OSMates-$version.dmg")"
                type="application/octet-stream" sparkle:edSignature="fake-signature"/>
EOF
    if [[ "$version" == 0.2.0 ]]; then
        echo "delta" >"$folder/OSMates0.2.0-0.1.0.delta"
        cat <<EOF
            <sparkle:deltas>
                <enclosure url="${URL:-$OLD}OSMates0.2.0-0.1.0.delta" sparkle:deltaFrom="0.1.0" length="6"
                    type="application/octet-stream" sparkle:edSignature="fake-signature"/>
            </sparkle:deltas>
EOF
    fi
    echo '        </item>'
}

# published <version>[:beta]...: the branch's feed, signed, and the releases with the items' files, nothing else.
published() {
    rm -rf "$FAKE_CURL_FILES" "$WORK/release"
    mkdir -p "$FAKE_CURL_FILES" "$WORK/release"
    ASSETS=()
    local version body="$WORK/published.xml"
    {
        echo '<?xml version="1.0" standalone="yes"?>'
        echo '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">'
        echo '    <channel>'
        echo '        <title>OSMates</title>'
        for version in "$@"; do
            if [[ "$version" == *:beta ]]; then
                item "${version%:*}" beta
            else
                item "$version"
            fi
        done
        echo '    </channel>'
        echo '</rss>'
    } >"$body"
    "$SCRIPTS/fakes/sparkle/sign_update" "$body" >/dev/null
    publish_feed <"$body"
    releases "${ASSETS[@]}"
}

# release <version> [beta] [<variable>=<value> ...]: fetch, then write, as release.sh runs them.
release() {
    local version="$1" channel="" tag
    shift
    if [[ "${1:-}" == beta ]]; then
        channel=beta
        shift
    fi
    tag="v$version${channel:+-beta.1}"
    echo "dmg of $version" >"$WORK/release/OSMates-$version.dmg"
    env "$@" "$APPCAST" fetch "$WORK/release/feed" "$version" "$tag" &&
        env OSMATES_DOWNLOADS="$RELEASES/$tag/" OSMATES_RELEASE_DATE=2026-12-03T08:30:00Z \
            SPARKLE_BIN="$SCRIPTS/fakes/sparkle" SPARKLE_PRIVATE_KEY=test-key "$@" \
            "$APPCAST" write "$WORK/release/OSMates-$version.dmg" "$WORK/release/feed" ${channel:+"$channel"}
}

# writes|stops <version> [beta] [<variable>=<value> ...]
writes() {
    local output
    output="$(release "$@" 2>&1)" || fail "write refused $*: $output"
}

stops() {
    local reason="$1" output
    shift
    if output="$(release "$@" 2>&1)"; then
        fail "write took $*"
    elif [[ "$output" != *"$reason"* ]]; then
        fail "write refused $* for another reason: $output"
    fi
}

WRITTEN="$WORK/release/feed/appcast.xml"

# channel_of <version>: its item's channel in the written feed, default without one, none without the item.
channel_of() {
    local item="//item[*[local-name()='version']='$1']" channel
    if [[ "$(xmllint --xpath "count($item)" "$WRITTEN" 2>/dev/null)" != 1 ]]; then
        echo none
        return
    fi
    channel="$(xmllint --xpath "string($item/*[local-name()='channel'])" "$WRITTEN")"
    echo "${channel:-default}"
}

# has <version>=<channel>...
has() {
    local pair found
    for pair in "$@"; do
        found="$(channel_of "${pair%%=*}")"
        [[ "$found" == "${pair#*=}" ]] || fail "the written feed has ${pair%%=*} on $found, not ${pair#*=}"
    done
}

# names <url>...: the written feed's enclosures, the items' and their deltas', are these.
names() {
    local found expected
    found="$(xmllint --xpath '//enclosure/@url' "$WRITTEN" | sed -n 's/^ *url="\(.*\)"$/\1/p' | sort)"
    expected="$(printf '%s\n' "$@" | sort)"
    [[ "$found" == "$expected" ]] || fail "the written feed names $(tr '\n' ' ' <<<"$found")"
}

signed_once() {
    [[ "$(grep -o '<!-- sparkle-signatures:' "$WRITTEN" | wc -l | tr -d ' ')" == 1 ]] ||
        fail "the written feed has no single signature"
    "$SCRIPTS/fakes/sparkle/sign_update" --verify "$WRITTEN" || fail "the written feed's signature does not cover it"
}

# The first release from a tag: 0.1.0's and 0.2.0's files move from downloads.osmates.com to their releases, and the
# new release names its own disk image and deltas in its own.
BETAS=""
published 0.1.0:beta 0.2.0:beta
writes 0.3.0 beta
has 0.3.0=beta 0.2.0=beta 0.1.0=beta
names "$RELEASES/v0.1.0-beta.1/OSMates-0.1.0.dmg" "$RELEASES/v0.2.0-beta.1/OSMates-0.2.0.dmg" \
    "$RELEASES/v0.2.0-beta.1/OSMates0.2.0-0.1.0.delta" "$RELEASES/v0.3.0-beta.1/OSMates-0.3.0.dmg" \
    "$RELEASES/v0.3.0-beta.1/OSMates0.3.0-0.1.0.delta" "$RELEASES/v0.3.0-beta.1/OSMates0.3.0-0.2.0.delta"
signed_once
for name in OSMates-0.1.0.dmg OSMates-0.2.0.dmg; do
    grep -qx "GET $OLD$name" "$FAKE_CURL_FILES/.requests" ||
        fail "write did not take $name from its enclosure: $(cat "$FAKE_CURL_FILES/.requests")"
done
grep -qx "HEAD $RELEASES/v0.2.0-beta.1/OSMates0.2.0-0.1.0.delta" "$FAKE_CURL_FILES/.requests" ||
    fail "write did not check that 0.2.0's delta answers in its release"

# The next one reads them there.
URL="$RELEASES/v0.2.0-beta.1/" published 0.2.0:beta
writes 0.3.0 beta
grep -qx "GET $RELEASES/v0.2.0-beta.1/OSMates-0.2.0.dmg" "$FAKE_CURL_FILES/.requests" ||
    fail "write did not take 0.2.0 from its release: $(cat "$FAKE_CURL_FILES/.requests")"

# The first release of the default channel into a feed of betas keeps the newest beta.
published 0.1.0:beta 0.2.0:beta
writes 1.0.0
has 1.0.0=default 0.2.0=beta 0.1.0=beta

# A beta after a stable release keeps the stable one, which a beta build also takes.
BETAS="1.1.0"
published 0.2.0:beta 1.0.0
writes 1.1.0 beta
has 1.1.0=beta 1.0.0=default 0.2.0=beta
names "$RELEASES/v0.2.0-beta.1/OSMates-0.2.0.dmg" "$RELEASES/v0.2.0-beta.1/OSMates0.2.0-0.1.0.delta" \
    "$RELEASES/v1.0.0/OSMates-1.0.0.dmg" "$RELEASES/v1.1.0-beta.1/OSMates-1.1.0.dmg" \
    "$RELEASES/v1.1.0-beta.1/OSMates1.1.0-0.2.0.delta" "$RELEASES/v1.1.0-beta.1/OSMates1.1.0-1.0.0.delta"
BETAS=""

# A feed that lost the other channel's newest item is never written.
published 0.1.0:beta 0.2.0:beta
stops "the appcast lost 0.2.0, the newest item of the other channel" 1.0.0 FAKE_SPARKLE_DROPS=0.2.0
BETAS="1.1.0"
published 0.2.0:beta 1.0.0
stops "the appcast lost 1.0.0, the newest item of the other channel" 1.1.0 beta FAKE_SPARKLE_DROPS=1.0.0

# Sparkle takes the item's minimum from the app's LSMinimumSystemVersion, which is the deployment target (ADR-0221).
floor="$(sed -n 's/^MACOSX_DEPLOYMENT_TARGET *= *//p' "$SCRIPTS/../../Configs/Shared.xcconfig")"
published 0.2.0:beta 1.0.0
stops "1.1.0's minimum system version is 27.0, not $floor" 1.1.0 beta FAKE_SPARKLE_MINIMUM=27.0
BETAS=""

# An earlier disk image must be the file its item describes: its length, and its signature but in a dry run.
published 0.1.0:beta 0.2.0:beta
echo "longer than the item says" >"$FAKE_CURL_FILES/downloads.osmates.com/OSMates-0.1.0.dmg"
stops "OSMates-0.1.0.dmg from ${OLD}OSMates-0.1.0.dmg has 26 bytes, not the 7 its item names" 0.3.0 beta
published 0.1.0:beta 0.2.0:beta
stops "OSMates-0.2.0.dmg from ${OLD}OSMates-0.2.0.dmg does not match its EdDSA signature" 0.3.0 beta \
    FAKE_SPARKLE_BAD=OSMates-0.2.0.dmg
published 0.1.0:beta 0.2.0:beta
writes 0.3.0 beta FAKE_SPARKLE_BAD=OSMates-0.2.0.dmg OSMATES_APPCAST_DRY_RUN=1

# Every other item's files are in its own published release and answer there.
published 0.1.0:beta 0.2.0:beta
releases v0.2.0-beta.1=OSMates-0.2.0.dmg,OSMates0.2.0-0.1.0.delta
stops "the appcast names OSMates-0.1.0.dmg, which no single published GitHub release has" 0.3.0 beta
published 0.1.0:beta 0.2.0:beta
rm "$FAKE_CURL_FILES/github.com/osmates/osmates/releases/download/v0.2.0-beta.1/OSMates0.2.0-0.1.0.delta"
stops "$RELEASES/v0.2.0-beta.1/OSMates0.2.0-0.1.0.delta does not answer with its 6 bytes" 0.3.0 beta

# generate_appcast makes an earlier release's deltas again, which must be the bytes that release published.
published 0.1.0:beta 0.2.0:beta
stops "the appcast gives OSMates0.2.0-0.1.0.delta 7 bytes, and the published feed 6" 0.3.0 beta \
    FAKE_SPARKLE_REMAKES=OSMates0.2.0-0.1.0.delta

# 0.1.0's feed named its files on osmates.com, an https address like any other.
URL=https://osmates.com/beta/files/ published 0.1.0:beta
mkdir -p "$FAKE_CURL_FILES/osmates.com/beta/files"
cp "$FAKE_CURL_FILES/downloads.osmates.com/OSMates-0.1.0.dmg" "$FAKE_CURL_FILES/osmates.com/beta/files/"
writes 0.2.0 beta
URL=http://downloads.osmates.com/ published 0.1.0:beta
stops "the appcast names http://downloads.osmates.com/OSMates-0.1.0.dmg, which is not an https URL" 0.2.0 beta

if [[ $failures -gt 0 ]]; then
    exit 1
fi
echo "appcast.sh fetch, earlier, url, and write's downloads, date, channels, minimum and releases: all cases passed."
