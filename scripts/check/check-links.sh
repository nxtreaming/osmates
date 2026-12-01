#!/bin/sh
# Local links and anchors in the repository's Markdown files, offline; osmates.com checks external links. Skipped
# without lychee.
set -eu

cd "$(dirname "$0")/../.."
if ! command -v lychee >/dev/null 2>&1; then
    echo "check-links: skipped, lychee is not installed: brew install lychee"
    exit 0
fi
git ls-files -z --cached --others --exclude-standard '*.md' | tr '\0' '\n' | while IFS= read -r path; do
    if [ -f "$path" ]; then
        printf '%s\n' "$path"
    fi
done | lychee --offline --include-fragments --no-progress --files-from -
