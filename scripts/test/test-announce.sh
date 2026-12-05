#!/usr/bin/env bash
set -euo pipefail

# Nothing is posted: --print, or scripts/test/fakes/curl in place of curl (ADR-0154).

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export PATH="$SCRIPTS/fakes:$PATH" FAKE_CURL_FOLDER="$WORK/curl"
mkdir -p "$WORK/root/docs/releases" "$FAKE_CURL_FOLDER"
unset DISCORD_RELEASES_WEBHOOK
WEBHOOK=https://discord.com/api/webhooks/1234567890/secret-token_ABC
failures=0

fail() {
    echo "FAIL: $*"
    failures=$((failures + 1))
}

announce() {
    (
        # shellcheck source=announce.sh
        source "$SCRIPTS/../release/announce.sh"
        ROOT="$WORK/root"
        main "$@"
    )
}

notes() {
    cat >"$WORK/root/docs/releases/$1.md"
}

# section <heading> <bytes>: a heading and lines of text up to about that many bytes.
section() {
    printf '## %s\n\n' "$1"
    local written=0
    while [[ $written -lt $2 ]]; do
        echo "- A change that takes one line of the notes, as most of them do."
        written=$((written + 66))
    done
    echo
}

description() {
    jq -r '.embeds[0].description' <<<"$1"
}

notes 0.2.0 <<'EOF'
## Added

- Beta updates connect with your Discord account.

## Fixed

- @everyone and <@123> stay plain text.
EOF
printed="$(announce --print v0.2.0-beta.1)"
[[ "$(jq -r .username <<<"$printed")" == OSMates ]] || fail "the post is not named OSMates: $printed"
[[ "$(jq -r .content <<<"$printed")" == "OSMates 0.2.0 is out." ]] || fail "the line is $(jq .content <<<"$printed")"
[[ "$(jq -r '.embeds[0].title' <<<"$printed")" == "OSMates 0.2.0" ]] || fail "the title is wrong: $printed"
[[ "$(jq -r '.embeds[0].url' <<<"$printed")" == https://github.com/osmates/osmates/releases/tag/v0.2.0-beta.1 ]] ||
    fail "the embed links elsewhere: $printed"
[[ "$(jq -c .allowed_mentions <<<"$printed")" == '{"parse":[]}' ]] || fail "it may mention someone: $printed"
[[ "$(jq '.embeds | length' <<<"$printed")" == 1 ]] || fail "it has more than one embed"
expected="$(cat "$WORK/root/docs/releases/0.2.0.md")"$'\n\nFull notes in the update window.'
[[ "$(description "$printed")" == "$expected" ]] || fail "short notes are not whole: $(description "$printed")"

# Long notes stop before a heading, with the line after them, within 4,096 bytes.
{
    section Added 1500
    section Changed 1500
    section Fixed 1500
    section Security 300
} | notes 0.3.0
printed="$(announce --print v0.3.0-beta.1)"
text="$(description "$printed")"
[[ $(LC_ALL=C printf '%s' "$text" | wc -c) -le 4096 ]] || fail "the description is over 4,096 bytes"
[[ "$text" == *$'\n\nFull notes in the update window.' ]] || fail "the description does not end with the update window"
cut="${text%$'\n\nFull notes in the update window.'}"
[[ "$cut" == *"## Changed"* && "$cut" != *"## Fixed"* ]] || fail "the notes are not cut before Fixed"
grep -qxF -- "$(tail -1 <<<"$cut")" "$WORK/root/docs/releases/0.3.0.md" || fail "the cut is inside a line"
[[ "$(cat "$WORK/root/docs/releases/0.3.0.md")" == "$cut"$'\n\n'"## Fixed"* ]] || fail "the cut is not right before Fixed"

# A first section longer than the limit is cut at a line; a code block's comment is no heading.
{
    printf '## Added\n\n```sh\n# a comment, not a heading\n```\n\n'
    section Changed 5000 | sed 1,2d
} | notes 0.4.0
text="$(description "$(announce --print v0.4.0-beta.1)")"
[[ $(LC_ALL=C printf '%s' "$text" | wc -c) -le 4096 ]] || fail "a long first section is over 4,096 bytes"
[[ "$text" == *"# a comment, not a heading"* && "$text" == *"- A change"* ]] ||
    fail "the cut is at the code block's comment: $text"

# Characters past ASCII count by their bytes, and stay whole.
{
    section "Added" 1000
    printf '## Fixed\n\n'
    for _ in $(seq 120); do echo "- Đã sửa: tên máy có dấu, và một biểu tượng 🖥️ nữa."; done
} | notes 0.5.0
text="$(description "$(announce --print v0.5.0-beta.1)")"
[[ $(LC_ALL=C printf '%s' "$text" | wc -c) -le 4096 ]] || fail "multibyte notes are over 4,096 bytes"
[[ "$text" != *"## Fixed"* ]] || fail "multibyte notes are not cut before Fixed"

# Without the secret nothing is posted and nothing fails.
rm -f "$FAKE_CURL_FOLDER"/*
output="$(announce v0.2.0-beta.1)" || fail "announce without a webhook failed: $output"
[[ "$output" == *"DISCORD_RELEASES_WEBHOOK is unset"* ]] || fail "the skip says $output"
[[ ! -f "$FAKE_CURL_FOLDER/arguments" ]] || fail "curl ran without a webhook"

# What reaches curl: the URL only in its config, the message as the body.
output="$(DISCORD_RELEASES_WEBHOOK="$WEBHOOK" announce v0.2.0-beta.1)" || fail "the post failed: $output"
[[ "$(cat "$FAKE_CURL_FOLDER/url")" == "$WEBHOOK?wait=true" ]] || fail "curl got $(cat "$FAKE_CURL_FOLDER/url")"
grep -q secret-token "$FAKE_CURL_FOLDER/arguments" && fail "the webhook is on curl's command line"
grep -qx "Content-Type: application/json" "$FAKE_CURL_FOLDER/headers" || fail "the body is not sent as JSON"
[[ "$(jq -S . "$FAKE_CURL_FOLDER/body")" == "$(jq -S . <<<"$(announce --print v0.2.0-beta.1)")" ]] ||
    fail "the body is not the printed message"
[[ "$output" == "Posted OSMates 0.2.0 to #osmates-releases." ]] || fail "the post says $output"

# Run as a program, as the release job runs it.
mkdir -p "$WORK/root/scripts/release"
cp "$SCRIPTS/../release/announce.sh" "$SCRIPTS/../release/github.sh" "$WORK/root/scripts/release/"
rm -f "$FAKE_CURL_FOLDER"/*
output="$("$WORK/root/scripts/release/announce.sh" v0.2.0-beta.1)" || fail "the program without a webhook failed: $output"
[[ "$output" == *"DISCORD_RELEASES_WEBHOOK is unset"* && ! -f "$FAKE_CURL_FOLDER/arguments" ]] ||
    fail "the program without a webhook says $output"
output="$(DISCORD_RELEASES_WEBHOOK="$WEBHOOK" "$WORK/root/scripts/release/announce.sh" v0.2.0-beta.1)" ||
    fail "the program's post failed: $output"
[[ "$output" == "Posted OSMates 0.2.0 to #osmates-releases." ]] || fail "the program's post says $output"
[[ "$(jq -S . "$FAKE_CURL_FOLDER/body")" == "$(jq -S . <<<"$(announce --print v0.2.0-beta.1)")" ]] ||
    fail "the program posted another message"

# refuses <part of the error> <announce's arguments...>, with the variables already set.
refuses() {
    local reason="$1" output
    shift
    if output="$(announce "$@" 2>&1)"; then
        fail "announce $* was taken"
    elif [[ "$output" != *"$reason"* ]]; then
        fail "announce $* was refused for another reason: $output"
    elif [[ "$output" == *secret-token* ]]; then
        fail "announce $* shows the webhook: $output"
    fi
}

export FAKE_CURL_EXIT=22 FAKE_CURL_ANSWER='{"message": "Unknown Webhook", "code": 10015}'
DISCORD_RELEASES_WEBHOOK="$WEBHOOK" refuses "Discord did not take the post: curl exited 22: {\"message\": \"Unknown Webhook\"" \
    v0.2.0-beta.1
unset FAKE_CURL_EXIT FAKE_CURL_ANSWER
DISCORD_RELEASES_WEBHOOK=https://example.com/api/webhooks/1/x refuses "is not the URL of a Discord webhook" v0.2.0-beta.1
DISCORD_RELEASES_WEBHOOK="$WEBHOOK" refuses "docs/releases/9.9.9.md is missing" v9.9.9
refuses "is not a release's tag" --print 0.2.0
refuses "usage" --print

if [[ $failures -gt 0 ]]; then
    exit 1
fi
echo "announce.sh: all cases passed."
