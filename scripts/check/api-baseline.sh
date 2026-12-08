#!/usr/bin/env bash
set -euo pipefail

# Usage: api-baseline.sh <folder>
# Unpacks the reference of the last release into <folder>: docs/reference and Configs/Shared.xcconfig at the highest
# stable tag v<x.y.z>, or before any the highest beta, whose comparison only prints notices; the tag goes in
# <folder>/tag. Without a release the folder stays empty, which APIBaselineTests read as nothing to compare (ADR-0130).

[[ $# -eq 1 ]] || {
    echo "usage: $0 <folder>" >&2
    exit 64
}
FOLDER="$1"
rm -rf "$FOLDER"
mkdir -p "$FOLDER"

# A runner's network can fail a name lookup for a while: each fetch gets three tries, 10 and then 20 s apart.
with_retries() {
    local attempt=1
    until "$@"; do
        ((attempt < 3)) || return 1
        echo "$1 $2 failed; trying again in $((attempt * 10)) s" >&2
        sleep $((attempt * 10))
        attempt=$((attempt + 1))
    done
}

# A failed ls-remote stops here rather than reading as no release.
REFS="$(with_retries git ls-remote --tags --refs origin 'v*')"
TAGS="$(sed 's|.*refs/tags/||' <<<"$REFS" | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+(-beta\.[0-9]+)?$' || true)"
# Stable tags and betas apart, so sort -V never weighs a beta against its release.
TAG="$({ grep -v -- '-beta\.' || true; } <<<"$TAGS" | sort -V | tail -n 1)"
[[ -n "$TAG" ]] || TAG="$(sort -V <<<"$TAGS" | tail -n 1)"
if [[ -z "$TAG" ]]; then
    echo "::notice title=API::no release to compare with"
    exit 0
fi

# --depth on a full clone would make it, and every worktree that shares its .git, shallow.
if [[ "$(git rev-parse --is-shallow-repository)" == true ]]; then
    with_retries git fetch --quiet --no-tags --depth=1 origin "refs/tags/$TAG:refs/tags/$TAG"
else
    with_retries git fetch --quiet --no-tags origin "refs/tags/$TAG:refs/tags/$TAG"
fi
git archive "$TAG" docs/reference Configs/Shared.xcconfig | tar -x -C "$FOLDER"
echo "$TAG" >"$FOLDER/tag"
echo "The API is compared with $TAG."
