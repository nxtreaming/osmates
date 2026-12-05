#!/usr/bin/env bash
set -euo pipefail

# Usage: announce.sh [--print] <tag>
# Posts the tag's release to #osmates-releases, linking its GitHub release, which never changes. Skips without
# DISCORD_RELEASES_WEBHOOK, whose URL never reaches a command line or the log (ADR-0154, ADR-0230).

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# An embed's description holds 4,096 characters; a byte count is never smaller.
LIMIT=4096
MORE="Full notes in the update window."

die() {
    echo "error: $*" >&2
    exit 1
}

# shellcheck source=scripts/release/github.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/github.sh"

# cut <bytes> <file>: whole, else up to the last fitting heading outside a code block, else the last fitting line.
cut_notes() {
    LC_ALL=C awk -v limit="$1" '
        { text[NR] = $0 }
        END {
            size = 0; heading = 0; line = 0; fence = 0
            for (i = 1; i <= NR; i++) {
                if (i > 1 && !fence && text[i] ~ /^#/ && size <= limit) heading = i - 1
                if (text[i] ~ /^```/) fence = !fence
                size += length(text[i]) + (i > 1)
                if (size <= limit) line = i
            }
            last = size <= limit ? NR : (heading > 0 ? heading : line)
            for (i = 1; i <= last; i++) print text[i]
        }' "$2"
}

message() {
    local notes description
    notes="$(cut_notes "$((LIMIT - ${#MORE} - 2))" "$1")"
    description="${notes:+$notes$'\n\n'}$MORE"
    jq -n --arg content "OSMates $VERSION is out." --arg title "OSMates $VERSION" --arg url "$RELEASES/tag/$TAG" \
        --arg description "$description" \
        '{username: "OSMates", content: $content, embeds: [{title: $title, url: $url, description: $description}],
          allowed_mentions: {parse: []}}'
}

# The URL goes to curl in a config it reads from a pipe; wait=true makes Discord answer a refusal with its reason.
post() {
    local answer status=0
    [[ "$DISCORD_RELEASES_WEBHOOK" =~ ^https://(discord|discordapp)\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$ ]] ||
        die "DISCORD_RELEASES_WEBHOOK is not the URL of a Discord webhook"
    answer="$(curl --config <(printf 'url = "%s?wait=true"\n' "$DISCORD_RELEASES_WEBHOOK") --silent --show-error \
        --fail-with-body --retry 3 --max-time 60 --header "Content-Type: application/json" --data-binary @- \
        <<<"$1" 2>&1)" || status=$?
    [[ $status -eq 0 ]] || die "Discord did not take the post: curl exited $status: $answer"
}

main() {
    local print=false notes payload
    if [[ "${1:-}" == --print ]]; then
        print=true
        shift
    fi
    [[ $# -eq 1 ]] || {
        echo "usage: $0 [--print] <tag>" >&2
        exit 64
    }
    TAG="$1"
    parse_tag "$TAG"
    if [[ "$print" == false && -z "${DISCORD_RELEASES_WEBHOOK:-}" ]]; then
        echo "DISCORD_RELEASES_WEBHOOK is unset: OSMates $VERSION is not posted to #osmates-releases."
        return 0
    fi
    notes="$ROOT/docs/releases/$VERSION.md"
    [[ -f "$notes" ]] || die "docs/releases/$VERSION.md is missing"
    payload="$(message "$notes")"
    if [[ "$print" == true ]]; then
        echo "$payload"
        return 0
    fi
    post "$payload"
    echo "Posted OSMates $VERSION to #osmates-releases."
}

# Sourced, it only defines the steps, for a test with another ROOT.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
