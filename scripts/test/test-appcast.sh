#!/usr/bin/env bash
set -euo pipefail

# Checks appcast.sh fetch against a fake bucket, which scripts/test/fakes/aws serves from a folder as R2's S3 API would,
# with every key at its root (ADR-0083, ADR-0216), earlier on a fetched feed (ADR-0094), and write with Sparkle's tools
# as scripts/test/fakes/sparkle, adding a release of either channel to a feed of the other.

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APPCAST="$SCRIPTS/../release/appcast.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BUCKET="$WORK/bucket"
mkdir -p "$BUCKET"
export PATH="$SCRIPTS/fakes:$PATH" FAKE_R2_BUCKET="$BUCKET"
export R2_ACCOUNT_ID=account R2_ACCESS_KEY_ID=key R2_SECRET_ACCESS_KEY=secret R2_BUCKET=osmates-downloads
unset OSMATES_DOWNLOADS SPARKLE_PRIVATE_KEY FAKE_SPARKLE_DROPS FAKE_SPARKLE_MINIMUM
DOWNLOADS=https://downloads.osmates.com/
failures=0

run() {
    env "$@" "$APPCAST" fetch "$WORK/feed" "$VERSION" 2>&1
}

# passes <version> [<variable>=<value> ...]
passes() {
    local output
    VERSION="$1"
    shift
    if ! output="$(run "$@")"; then
        echo "FAIL: fetch refused $VERSION $*: $output"
        failures=$((failures + 1))
    fi
}

# refuses <version> <part of the error> [<variable>=<value> ...]
refuses() {
    local reason="$2" output
    VERSION="$1"
    shift 2
    if output="$(run "$@")"; then
        echo "FAIL: fetch took $VERSION $*"
        failures=$((failures + 1))
    elif [[ "$output" != *"$reason"* ]]; then
        echo "FAIL: fetch refused $VERSION $* for another reason: $output"
        failures=$((failures + 1))
    fi
}

refuses 0.1.0 "set FIRST_RELEASE=1"
passes 0.1.0 FIRST_RELEASE=1
refuses 0.1 "is not three integers" FIRST_RELEASE=1

cat >"$BUCKET/appcast.xml" <<'EOF'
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
refuses 0.9.0 "is not newer than 0.9.0"
refuses 0.2.0 "is not newer than 0.9.0"
refuses 0.8.12 "is not newer than 0.9.0"
passes 0.9.1
passes 0.10.0
passes 1.0.0
refuses 0.10.0 "FIRST_RELEASE is set" FIRST_RELEASE=1

touch "$BUCKET/OSMates-0.10.0.dmg"
refuses 0.10.0 "osmates-downloads has OSMates-0.10.0.dmg already"
refuses 0.10.1 "set R2_ACCESS_KEY_ID R2_BUCKET" R2_ACCESS_KEY_ID= R2_BUCKET=
refuses 0.10.1 "could not read OSMates-0.10.1.dmg in osmates-downloads" FAKE_R2_DENIED=1
grep -q "^head-object osmates-downloads OSMates-0.10.0.dmg$" "$BUCKET/.calls" ||
    { echo "FAIL: fetch did not ask the bucket for the DMG: $(cat "$BUCKET/.calls")"; failures=$((failures + 1)); }

# finds <version or nothing> [beta]
finds() {
    local expected="$1" output
    shift
    if ! output="$("$APPCAST" earlier "$WORK/fetched" "$@" 2>&1)" || [[ "$output" != "$expected" ]]; then
        echo "FAIL: earlier $* printed '$output', not '$expected'"
        failures=$((failures + 1))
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

# write names the files under OSMATES_DOWNLOADS, which it needs before it looks for Sparkle.
for downloads in "" https://downloads.osmates.com; do
    if output="$(OSMATES_DOWNLOADS="$downloads" "$APPCAST" write "$WORK/OSMates-1.0.0.dmg" "$WORK/written" 2>&1)" ||
        [[ "$output" != *"set OSMATES_DOWNLOADS to the URL the appcast names its files under, ending in /"* ]]; then
        echo "FAIL: write took OSMATES_DOWNLOADS '$downloads': $output"
        failures=$((failures + 1))
    fi
done

# write dates the item the release commit's date, which it needs before it looks for Sparkle.
for date in "" 2026-11-10 "2026-11-10 08:30:00"; do
    if output="$(OSMATES_DOWNLOADS="$DOWNLOADS" OSMATES_RELEASE_DATE="$date" \
        "$APPCAST" write "$WORK/OSMates-1.0.0.dmg" "$WORK/written" 2>&1)" ||
        [[ "$output" != *"set OSMATES_RELEASE_DATE to the release commit's date in UTC"* ]]; then
        echo "FAIL: write took OSMATES_RELEASE_DATE '$date': $output"
        failures=$((failures + 1))
    fi
done

# item <version> [beta]: an item of the published feed, its disk image at the bucket's root.
item() {
    echo "x$1" >"$BUCKET/OSMates-$1.dmg"
    cat <<EOF
        <item>
            <title>$1</title>
            <sparkle:version>$1</sparkle:version>
            <sparkle:shortVersionString>$1</sparkle:shortVersionString>
            ${2:+<sparkle:channel>$2</sparkle:channel>}
            <enclosure url="${URL:-$DOWNLOADS}OSMates-$1.dmg" length="3" type="application/octet-stream"
                sparkle:edSignature="fake-signature"/>
        </item>
EOF
}

# published <item arguments>...: the bucket's feed, with the items' disk images and nothing else.
published() {
    rm -rf "$BUCKET" "$WORK/release"
    mkdir -p "$BUCKET" "$WORK/release"
    {
        echo '<?xml version="1.0" standalone="yes"?>'
        echo '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">'
        echo '    <channel>'
        echo '        <title>OSMates</title>'
        local version
        for version in "$@"; do
            item "${version%:*}" "$([[ "$version" == *:beta ]] && echo beta)"
        done
        echo '    </channel>'
        echo '</rss>'
    } >"$WORK/appcast.new"
    mv "$WORK/appcast.new" "$BUCKET/appcast.xml"
}

# release <version> [beta] [<variable>=<value> ...]: fetch, then write, as release.sh runs them.
release() {
    local version="$1" channel=""
    shift
    if [[ "${1:-}" == beta ]]; then
        channel=beta
        shift
    fi
    echo "dmg of $version" >"$WORK/release/OSMates-$version.dmg"
    env "$@" "$APPCAST" fetch "$WORK/release/feed" "$version" &&
        env OSMATES_DOWNLOADS="$DOWNLOADS" OSMATES_RELEASE_DATE=2026-12-03T08:30:00Z \
            SPARKLE_BIN="$SCRIPTS/fakes/sparkle" SPARKLE_PRIVATE_KEY=test-key "$@" \
            "$APPCAST" write "$WORK/release/OSMates-$version.dmg" "$WORK/release/feed" ${channel:+"$channel"}
}

# writes|stops <version> [beta] [<variable>=<value> ...]
writes() {
    local output
    if ! output="$(release "$@" 2>&1)"; then
        echo "FAIL: write refused $*: $output"
        failures=$((failures + 1))
    fi
}

stops() {
    local reason="$1" output
    shift
    if output="$(release "$@" 2>&1)"; then
        echo "FAIL: write took $*"
        failures=$((failures + 1))
    elif [[ "$output" != *"$reason"* ]]; then
        echo "FAIL: write refused $* for another reason: $output"
        failures=$((failures + 1))
    fi
}

# channel_of <version>: its item's channel in the written feed, default without one, none without the item.
channel_of() {
    local feed="$WORK/release/feed/appcast.xml" item="//item[*[local-name()='version']='$1']" channel
    if [[ "$(xmllint --xpath "count($item)" "$feed" 2>/dev/null)" != 1 ]]; then
        echo none
        return
    fi
    channel="$(xmllint --xpath "string($item/*[local-name()='channel'])" "$feed")"
    echo "${channel:-default}"
}

# has <version>=<channel>...
has() {
    local pair found
    for pair in "$@"; do
        found="$(channel_of "${pair%%=*}")"
        if [[ "$found" != "${pair#*=}" ]]; then
            echo "FAIL: the written feed has ${pair%%=*} on $found, not ${pair#*=}"
            failures=$((failures + 1))
        fi
    done
}

# The first release of the default channel into a feed of betas keeps the newest beta.
published 0.1.0:beta 0.2.0:beta
writes 1.0.0
has 1.0.0=default 0.2.0=beta 0.1.0=beta
for name in OSMates-0.1.0.dmg OSMates-0.2.0.dmg; do
    if ! grep -qx "get-object osmates-downloads $name" "$BUCKET/.calls"; then
        echo "FAIL: write did not take $name from the bucket's root: $(cat "$BUCKET/.calls")"
        failures=$((failures + 1))
    fi
done

# A beta after a stable release keeps the stable one, which a beta build also takes.
published 0.2.0:beta 1.0.0
writes 1.1.0 beta
has 1.1.0=beta 1.0.0=default 0.2.0=beta

# A feed that lost the other channel's newest item is never written.
published 0.1.0:beta 0.2.0:beta
stops "the appcast lost 0.2.0, the newest item of the other channel" 1.0.0 FAKE_SPARKLE_DROPS=0.2.0
published 0.2.0:beta 1.0.0
stops "the appcast lost 1.0.0, the newest item of the other channel" 1.1.0 beta FAKE_SPARKLE_DROPS=1.0.0

# Sparkle takes the item's minimum from the app's LSMinimumSystemVersion, which is the deployment target (ADR-0221).
floor="$(sed -n 's/^MACOSX_DEPLOYMENT_TARGET *= *//p' "$SCRIPTS/../../Configs/Shared.xcconfig")"
published 0.2.0:beta 1.0.0
stops "1.1.0's minimum system version is 27.0, not $floor" 1.1.0 beta FAKE_SPARKLE_MINIMUM=27.0

# 0.1.0's feed named its files on osmates.com; the feed at the bucket's root names none there.
URL=https://osmates.com/beta/files/ published 0.1.0:beta
stops "the appcast names https://osmates.com/beta/files/OSMates-0.1.0.dmg, which is not a DMG of $DOWNLOADS" 0.2.0 beta

if [[ $failures -gt 0 ]]; then
    exit 1
fi
echo "appcast.sh fetch, earlier, and write's downloads, date, channels and minimum: all cases passed."
