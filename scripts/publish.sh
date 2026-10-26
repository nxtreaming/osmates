#!/usr/bin/env bash
set -euo pipefail

# Usage: publish.sh <folder>
# Uploads the new DMGs and deltas to R2, with the SPDX documents and source archives beside them (ADR-0087), then
# appcast.xml (ADR-0083).

DOWNLOADS=https://downloads.osmates.com/

die() {
    echo "error: $*" >&2
    exit 1
}

[[ $# -eq 1 ]] || {
    echo "usage: $0 <folder>" >&2
    exit 64
}
FOLDER="$1"
[[ -f "$FOLDER/appcast.xml" ]] || die "$FOLDER has no appcast.xml: run make release first"
# A trial feed made with OSMATES_DOWNLOADS names files elsewhere.
if xmllint --xpath '//enclosure/@url' "$FOLDER/appcast.xml" | sed -n 's/^ *url="\(.*\)"$/\1/p' |
    grep -qv "^$DOWNLOADS"; then
    die "$FOLDER/appcast.xml names files outside $DOWNLOADS"
fi
missing=()
for variable in R2_ACCOUNT_ID R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_BUCKET; do
    [[ -n "${!variable:-}" ]] || missing+=("$variable")
done
[[ ${#missing[@]} -eq 0 ]] || die "set ${missing[*]}: the R2 API token's values for the bucket"
command -v aws >/dev/null || die "the upload needs the AWS CLI: brew install awscli"

export AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" AWS_DEFAULT_REGION=auto
# R2 takes the checksums the S3 API requires, not the ones newer AWS CLIs add to every request.
export AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required

s3api() {
    aws s3api "$1" --endpoint-url "https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com" --bucket "$R2_BUCKET" "${@:2}"
}

# <name> <content type> <cache control>, with the file's SHA-256, which a later publish compares.
put() {
    s3api put-object --key "$1" --body "$FOLDER/$1" --content-type "$2" --cache-control "$3" \
        --metadata "sha256=$(digest "$1")" >/dev/null
    echo "Uploaded $1."
}

digest() {
    shasum -a 256 "$FOLDER/$1" | cut -d ' ' -f 1
}

# The SHA-256 the bucket keeps for <name>, None for an object put without one, nothing when there is no object.
published_digest() {
    local output status=0
    output="$(s3api head-object --key "$1" --query Metadata.sha256 --output text 2>&1)" || status=$?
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
