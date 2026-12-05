# shellcheck shell=bash
# shellcheck disable=SC2034
# Where a release lives on GitHub and the tag it is made from (ADR-0230). The sourcing script defines die.

REPOSITORY=osmates/osmates
# Every build's SUFeedURL, which answers a 302 to the feed GitHub Pages serves from the branch appcast.
FEED=https://downloads.osmates.com/appcast.xml
PAGES_FEED=https://osmates.github.io/osmates/appcast.xml
FEED_BRANCH=appcast
RELEASES=https://github.com/$REPOSITORY/releases

# parse_tag <tag> sets VERSION and CHANNEL: v<version> is a release of the default channel, v<version>-beta.<n> a beta.
parse_tag() {
    local number='(0|[1-9][0-9]{0,8})'
    [[ "$1" =~ ^v$number\.$number\.$number(-beta\.[1-9][0-9]{0,8})?$ ]] ||
        die "$1 is not a release's tag: v<version>, or v<version>-beta.<n> for a beta, such as v0.3.0-beta.1"
    VERSION="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.${BASH_REMATCH[3]}"
    CHANNEL="${BASH_REMATCH[4]:+beta}"
}

# Before 1.0.0 every release is a beta.
check_tag_channel() {
    parse_tag "$1"
    [[ -n "$CHANNEL" || "${VERSION%%.*}" != 0 ]] ||
        die "$1 is a release of the default channel before 1.0.0, where every release is a beta: tag v$VERSION-beta.<n>"
}

# The folder of a tag's files, which its GitHub release serves.
downloads_of() {
    printf '%s/download/%s/\n' "$RELEASES" "$1"
}

# Every published release with its assets, in one array; a draft is nobody's yet.
published_releases() {
    local pages
    pages="$(gh api --paginate "repos/$REPOSITORY/releases")" || die "gh cannot list the releases of $REPOSITORY"
    jq -s '[add // [] | .[] | select(.draft | not) | {tag_name, assets: [.assets[]? | {name, size, digest}]}]' \
        <<<"$pages"
}

# Whether a published release has the tag; GitHub answers 404 for none and for a draft.
release_published() {
    local answer status=0
    answer="$(gh api "repos/$REPOSITORY/releases/tags/$1" --jq .draft 2>&1)" || status=$?
    if [[ $status -eq 0 ]]; then
        [[ "$answer" == false ]]
        return
    fi
    [[ "$answer" == *"HTTP 404"* ]] || die "gh cannot look up the release of $1: $answer"
    return 1
}

# answers <url> <length>: the last answer to a HEAD request without a credential, redirects followed, has that length.
answers() {
    local headers
    headers="$(curl --fail --silent --show-error --head --location --proto =https --proto-redir =https --retry 3 \
        --max-time 60 "$1")" || return 1
    headers="$(tr -d '\r' <<<"$headers" | awk 'tolower($1) == "content-length:" { size = $2 } END { print size }')"
    [[ "$headers" == "$2" ]]
}
