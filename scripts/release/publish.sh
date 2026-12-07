#!/usr/bin/env bash
set -euo pipefail

# Usage: publish.sh release <tag> <folder>
#        publish.sh appcast <tag> <folder>
#        publish.sh site <tag>
# The release job's publish, from the folder release.sh staged (ADR-0230). release makes the tag's GitHub release as a
# draft, checks every asset's digest against the build's and publishes it; appcast then commits the feed to the branch
# appcast while the branch still has the feed the build read, and waits until both feed addresses serve it; site moves
# the branch site to the tag's commit (ADR-0092). Each passes when its part is done already.

die() {
    echo "error: $*" >&2
    exit 1
}

# shellcheck source=scripts/release/github.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/github.sh"

# How long the appcast waits for GitHub Pages, in seconds, and between two looks.
WAIT="${OSMATES_PUBLISH_WAIT:-900}"
INTERVAL="${OSMATES_PUBLISH_INTERVAL:-20}"

usage() {
    echo "usage: $0 release <tag> <folder> | appcast <tag> <folder> | site <tag>" >&2
    exit 64
}

sha256_of() {
    shasum -a 256 "$1" | cut -d ' ' -f 1
}

# name, size and digest of each asset, as GitHub's API names a digest, one a line.
staged_assets() {
    local file
    for file in "$FOLDER/assets"/*; do
        printf '%s\t%s\tsha256:%s\n' "$(basename "$file")" "$(stat -f %z "$file")" "$(sha256_of "$file")"
    done | sort
}

listed_assets() {
    jq -r '.assets[] | [.name, (.size | tostring), (.digest // "none")] | @tsv' <<<"$1" | sort
}

# The drafts of the tag; GitHub lists them only to whoever may write.
drafts() {
    gh api --paginate "repos/$REPOSITORY/releases" |
        jq -s -c --arg tag "$TAG" '[add // [] | .[] | select(.draft and .tag_name == $tag)]'
}

staged() {
    [[ -f "$FOLDER/release.json" ]] || die "$FOLDER has no release.json: release.sh build stages the release there"
    [[ "$(jq -r .tag "$FOLDER/release.json")" == "$TAG" ]] ||
        die "$FOLDER is the release of $(jq -r .tag "$FOLDER/release.json"), not $TAG"
}

release() {
    staged
    [[ -f "$FOLDER/notes.md" && -f "$FOLDER/assets/OSMates-$VERSION.dmg" ]] ||
        die "$FOLDER has no notes.md and OSMates-$VERSION.dmg to publish"
    local published draft id url file name
    if release_published "$TAG"; then
        published="$(gh api "repos/$REPOSITORY/releases/tags/$TAG")" || die "gh cannot read the release $TAG"
        [[ "$(listed_assets "$published")" == "$(staged_assets)" ]] ||
            die "the published release $TAG has other files than this build: a published release never changes," \
                "so the next release needs a new MARKETING_VERSION"
        echo "The release $TAG is published with these files already."
        return 0
    fi
    for id in $(drafts | jq -r '.[].id'); do
        gh api -X DELETE "repos/$REPOSITORY/releases/$id" >/dev/null || die "gh cannot delete the draft $id of $TAG"
        echo "Deleted an earlier draft of $TAG."
    done
    local options=(--draft --verify-tag --title "OSMates $VERSION" --notes-file "$FOLDER/notes.md")
    [[ -z "$CHANNEL" ]] || options+=(--prerelease)
    gh release create "$TAG" "$FOLDER/assets"/* -R "$REPOSITORY" "${options[@]}" >/dev/null ||
        die "gh cannot make the draft of $TAG"
    draft="$(drafts | jq -c 'if length == 1 then .[0] else empty end')"
    [[ -n "$draft" ]] || die "GitHub lists no single draft of $TAG"
    [[ "$(listed_assets "$draft")" == "$(staged_assets)" ]] ||
        die "the draft of $TAG does not have the build's files and digests: $(diff <(listed_assets "$draft") \
            <(staged_assets) | tr '\n' ' ')"
    # A published release is immutable, and the latest is the newest of the default channel.
    gh api -X PATCH "repos/$REPOSITORY/releases/$(jq -r .id <<<"$draft")" -F draft=false \
        -f make_latest="$([[ -z "$CHANNEL" ]] && echo true || echo false)" >/dev/null || die "gh cannot publish $TAG"
    for file in "$FOLDER/assets"/*; do
        name="$(basename "$file")"
        url="$(downloads_of "$TAG")$name"
        answers "$url" "$(stat -f %z "$file")" || die "$url does not answer with its $(stat -f %z "$file") bytes"
    done
    echo "Published $RELEASES/tag/$TAG."
}

# serves <url> <sha256>: the address, redirects followed, serves those bytes.
serves() {
    local sum
    sum="$(curl --fail --silent --location --proto =https --proto-redir =https --max-time 60 "$1" | shasum -a 256)" ||
        return 1
    [[ "${sum%% *}" == "$2" ]]
}

# The feed changes in one commit through GitHub's API, which GitHub signs, and only while the branch has the blob the
# build read; no feed names a file before its release is published.
appcast() {
    staged
    local feed="$FOLDER/appcast.xml" read_blob new current sum
    [[ -f "$feed" ]] || die "$FOLDER has no appcast.xml: release.sh feed writes it"
    read_blob="$(jq -r '.appcastBlob // empty' "$FOLDER/release.json")"
    [[ -n "$read_blob" ]] || die "$FOLDER/release.json names no appcast the build read"
    release_published "$TAG" || die "$TAG is not published, and the appcast names its files"
    new="$(git hash-object "$feed")"
    current="$(gh api "repos/$REPOSITORY/contents/appcast.xml?ref=$FEED_BRANCH" --jq .sha)" ||
        die "gh cannot read appcast.xml on the branch $FEED_BRANCH"
    if [[ "$current" == "$new" ]]; then
        echo "The branch $FEED_BRANCH has this appcast already."
    else
        [[ "$current" == "$read_blob" ]] ||
            die "the branch $FEED_BRANCH changed since the build read its appcast: run the tag's release again"
        base64 -i "$feed" | tr -d '\n' |
            jq -R -c --arg message "OSMates $VERSION" --arg branch "$FEED_BRANCH" --arg sha "$read_blob" \
                '{message: $message, branch: $branch, sha: $sha, content: .}' |
            gh api -X PUT "repos/$REPOSITORY/contents/appcast.xml" --input - >/dev/null ||
            die "GitHub refused the appcast's commit to $FEED_BRANCH, which changed since the build read it:" \
                "run the tag's release again"
        echo "Committed the appcast with OSMates $VERSION to $FEED_BRANCH."
    fi
    gh api -X POST "repos/$REPOSITORY/pages/builds" >/dev/null || die "GitHub Pages does not build $FEED_BRANCH"
    sum="$(sha256_of "$feed")"
    local deadline=$((SECONDS + WAIT))
    until serves "$PAGES_FEED" "$sum" && serves "$FEED" "$sum"; do
        ((SECONDS < deadline)) || die "after $WAIT seconds, $PAGES_FEED or $FEED does not serve the new appcast"
        sleep "$INTERVAL"
    done
    echo "$FEED and $PAGES_FEED serve the appcast with OSMates $VERSION."
}

# GitHub refuses GITHUB_TOKEN a move across a change to .github/workflows, and the ruleset site refuses everyone but
# admins a move that is not a fast-forward; then the push is an admin's by hand.
site() {
    local commit current
    commit="$(gh api "repos/$REPOSITORY/commits/$TAG" --jq .sha)" || die "gh cannot read $TAG's commit"
    current="$(gh api "repos/$REPOSITORY/git/ref/heads/site" --jq .object.sha)" || die "gh cannot read the branch site"
    if [[ "$current" == "$commit" ]]; then
        echo "The branch site is at $TAG already."
        return 0
    fi
    if ! gh api -X PATCH "repos/$REPOSITORY/git/refs/heads/site" -f sha="$commit" -F force=true >/dev/null; then
        echo "GitHub refused to move site to $TAG. Move it by hand:"
        echo "git push --force origin $TAG^{commit}:refs/heads/site"
        exit 1
    fi
    echo "Moved site to $TAG."
}

[[ $# -ge 2 ]] || usage
COMMAND="$1"
TAG="$2"
parse_tag "$TAG"
case "$COMMAND" in
release | appcast)
    [[ $# -eq 3 ]] || usage
    FOLDER="$3"
    "$COMMAND"
    ;;
site)
    [[ $# -eq 2 ]] || usage
    site
    ;;
*) usage ;;
esac
