#!/usr/bin/env bash
set -euo pipefail

# Checks appcast.sh fetch and published against a fake bucket, which scripts/test/fakes/aws serves from a folder as R2's S3
# API would (ADR-0083, ADR-0092, ADR-0154), and earlier on a fetched feed (ADR-0094).

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APPCAST="$SCRIPTS/../release/appcast.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BUCKET="$WORK/bucket"
mkdir -p "$BUCKET/beta"
export PATH="$SCRIPTS/fakes:$PATH" FAKE_R2_FOLDER="$BUCKET"
export R2_ACCOUNT_ID=account R2_ACCESS_KEY_ID=key R2_SECRET_ACCESS_KEY=secret R2_BUCKET=osmates-downloads R2_FOLDER=beta/
unset OSMATES_DOWNLOADS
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

cat >"$BUCKET/beta/appcast.xml" <<'EOF'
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

touch "$BUCKET/beta/OSMates-0.10.0.dmg"
refuses 0.10.0 "osmates-downloads has OSMates-0.10.0.dmg already"
refuses 0.10.1 "set R2_ACCESS_KEY_ID R2_BUCKET" R2_ACCESS_KEY_ID= R2_BUCKET=
refuses 0.10.1 "could not read beta/OSMates-0.10.1.dmg in osmates-downloads" FAKE_R2_DENIED=1
grep -q "^head-object osmates-downloads beta/OSMates-0.10.0.dmg$" "$BUCKET/.calls" ||
    { echo "FAIL: fetch did not ask the bucket for the DMG: $(cat "$BUCKET/.calls")"; failures=$((failures + 1)); }

# answers <true or false> <version> [beta]
answers() {
    local expected="$1" output
    shift
    if ! output="$("$APPCAST" published "$WORK/published" "$@" 2>"$WORK/published.err")" ||
        [[ "$output" != "$expected" ]]; then
        echo "FAIL: published $* answered $output, not $expected: $(cat "$WORK/published.err")"
        failures=$((failures + 1))
    fi
}

# stops <part of the error> <version> [beta]
stops() {
    local reason="$1" output
    shift
    if output="$("$APPCAST" published "$WORK/published" "$@" 2>&1)"; then
        echo "FAIL: published $* answered $output"
        failures=$((failures + 1))
    elif [[ "$output" != *"$reason"* ]]; then
        echo "FAIL: published $* stopped for another reason: $output"
        failures=$((failures + 1))
    fi
}

touch "$BUCKET/beta/OSMates-0.9.0.dmg" "$BUCKET/beta/OSMates-0.2.0.dmg"
answers false 0.9.1
answers true 0.9.0
stops "is published on the channel '', not 'beta'" 0.9.0 beta
stops "the appcast's newest version is 0.9.0" 0.2.0 beta
stops "the appcast has no single item for 0.10.0" 0.10.0
rm "$BUCKET/beta/appcast.xml"
stops "osmates-downloads has OSMates-0.9.0.dmg, and no appcast.xml" 0.9.0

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
for downloads in "" https://osmates.com/beta/files; do
    if output="$(OSMATES_DOWNLOADS="$downloads" "$APPCAST" write "$WORK/OSMates-1.0.0.dmg" "$WORK/written" 2>&1)" ||
        [[ "$output" != *"set OSMATES_DOWNLOADS to the URL the appcast names its files under, ending in /"* ]]; then
        echo "FAIL: write took OSMATES_DOWNLOADS '$downloads': $output"
        failures=$((failures + 1))
    fi
done

# write dates the item the release commit's date, which it needs before it looks for Sparkle.
for date in "" 2026-11-10 "2026-11-10 08:30:00"; do
    if output="$(OSMATES_DOWNLOADS=https://downloads.osmates.com/ OSMATES_RELEASE_DATE="$date" \
        "$APPCAST" write "$WORK/OSMates-1.0.0.dmg" "$WORK/written" 2>&1)" ||
        [[ "$output" != *"set OSMATES_RELEASE_DATE to the release commit's date in UTC"* ]]; then
        echo "FAIL: write took OSMATES_RELEASE_DATE '$date': $output"
        failures=$((failures + 1))
    fi
done

if [[ $failures -gt 0 ]]; then
    exit 1
fi
echo "appcast.sh fetch, published, earlier and write's downloads and date: all cases passed."
