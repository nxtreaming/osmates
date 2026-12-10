#!/usr/bin/env bash
set -euo pipefail

# Usage: sync-strings.sh <derived data> [configuration]
# Brings each String Catalog in step with the strings its target's last build extracted, as an Xcode IDE build does and
# a command-line build does not: keys new in code are added, keys gone from code are marked stale or, with no
# translation, removed. `make build` runs it after xcodebuild.

[[ $# -ge 1 && $# -le 2 ]] || {
    echo "usage: $0 <derived data> [configuration]" >&2
    exit 64
}
INTERMEDIATES="$1/Build/Intermediates.noindex"
CONFIGURATION="${2:-Debug}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

# A target's catalogs, its project's build folder and the target. Xcode builds a package's target in <target>-t.build.
# The App Intents metadata's strings name their table: parameter summaries go to Localizable, phrases to AppShortcuts.
CATALOGS=(
    "OSMates/Localizable.xcstrings OSMates/AppShortcuts.xcstrings" "OSMates.build" OSMates
    "OSMatesWorker/Localizable.xcstrings" "OSMates.build" OSMatesWorker
    "OSMatesAppLauncher/Localizable.xcstrings" "OSMates.build" OSMatesAppLauncher
    "Packages/OSMatesKit/Sources/OSMatesInterface/Resources/Localizable.xcstrings" "OSMatesKit.build" OSMatesInterface
)

for ((i = 0; i < ${#CATALOGS[@]}; i += 3)); do
    catalogs=()
    for catalog in ${CATALOGS[i]}; do
        catalogs+=("$ROOT/$catalog")
    done
    builds="$INTERMEDIATES/${CATALOGS[i + 1]}/$CONFIGURATION"
    target="${CATALOGS[i + 2]}"
    arguments=()
    while IFS= read -r -d '' file; do
        arguments+=(--stringsdata "$file")
    done < <(find "$builds/$target.build" "$builds/$target-t.build" -path '*/Objects-normal/*' -name '*.stringsdata' \
        -print0 2>/dev/null)
    if [[ ${#arguments[@]} -eq 0 ]]; then
        echo "error: no strings extracted for $target in $builds; build $CONFIGURATION first" >&2
        exit 1
    fi
    xcrun xcstringstool sync "${catalogs[@]}" "${arguments[@]}"
done
