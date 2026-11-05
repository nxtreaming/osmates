#!/usr/bin/env bash
set -euo pipefail

# Usage: publish.sh <folder>
# Uploads the new DMGs and deltas to R2, with the SPDX documents and source archives beside them (ADR-0087), then
# appcast.xml (ADR-0083), to the bucket that serves OSMATES_DOWNLOADS, which `make publish` sets (ADR-0154).

DOWNLOADS="${OSMATES_DOWNLOADS:-}"

die() {
    echo "error: $*" >&2
    exit 1
}

# shellcheck source=r2.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/r2.sh"

[[ $# -eq 1 ]] || {
    echo "usage: $0 <folder>" >&2
    exit 64
}
FOLDER="$1"
[[ "$DOWNLOADS" == */ ]] || die "set OSMATES_DOWNLOADS to the URL the appcast names its files under, ending in /"
[[ -f "$FOLDER/appcast.xml" ]] || die "$FOLDER has no appcast.xml: run make release first"
# A trial feed made with another OSMATES_DOWNLOADS names files elsewhere.
if xmllint --xpath '//enclosure/@url' "$FOLDER/appcast.xml" | sed -n 's/^ *url="\(.*\)"$/\1/p' |
    grep -qv "^$DOWNLOADS"; then
    die "$FOLDER/appcast.xml names files outside $DOWNLOADS"
fi
r2_ready

# <name> <content type> <cache control>, with the file's SHA-256, which a later publish compares.
put() {
    s3api put-object --key "${R2_FOLDER:-}$1" --body "$FOLDER/$1" --content-type "$2" --cache-control "$3" \
        --metadata "sha256=$(digest "$1")" >/dev/null
    echo "Uploaded $1."
}

digest() {
    shasum -a 256 "$FOLDER/$1" | cut -d ' ' -f 1
}

# The SHA-256 the bucket keeps for <name>, None for an object put without one, nothing when there is no object.
published_digest() {
    local output status=0
    output="$(s3api head-object --key "${R2_FOLDER:-}$1" --query Metadata.sha256 --output text 2>&1)" || status=$?
    if [[ $status -eq 0 ]]; then
        echo "$output"
    elif ! grep -q '(404)' <<<"$output"; then
        die "could not look $1 up in $R2_BUCKET: $output"
    fi
}

shopt -s nullglob
for file in "$FOLDER"/*.dmg "$FOLDER"/*.delta "$FOLDER"/*.spdx.json "$FOLDER"/*-source.tar.gz; do
    name="$(basename "$file")"
    published="$(published_digest "$name")"
    if [[ "$published" == "$(digest "$name")" ]]; then
        continue
    elif [[ -n "$published" ]]; then
        die "$R2_BUCKET has another $name, which the appcast does not describe: a published file is never written" \
            "again, so set a new MARKETING_VERSION and release again"
    fi
    case "$name" in
    *.dmg) put "$name" application/x-apple-diskimage "public, max-age=31536000, immutable" ;;
    *.delta) put "$name" application/octet-stream "public, max-age=31536000, immutable" ;;
    *.spdx.json) put "$name" application/spdx+json "public, max-age=31536000, immutable" ;;
    *.tar.gz) put "$name" application/gzip "public, max-age=31536000, immutable" ;;
    esac
done
put appcast.xml application/xml "public, max-age=300"
