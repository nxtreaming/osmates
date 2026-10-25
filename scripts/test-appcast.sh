#!/usr/bin/env bash
set -euo pipefail

# Checks appcast.sh fetch against a local downloads folder (ADR-0083).

APPCAST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/appcast.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
DOWNLOADS="$WORK/downloads"
mkdir -p "$DOWNLOADS"
export OSMATES_DOWNLOADS="file://$DOWNLOADS/"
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

cat >"$DOWNLOADS/appcast.xml" <<'EOF'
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

touch "$DOWNLOADS/OSMates-0.10.0.dmg"
refuses 0.10.0 "is published already"

if [[ $failures -gt 0 ]]; then
    exit 1
fi
echo "appcast.sh fetch: all cases passed."
