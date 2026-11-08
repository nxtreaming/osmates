#!/usr/bin/env bash
set -euo pipefail

# Checks check-interface.sh --catalog on a fixture: a plain key, an interpolation and a plural each fail when the
# catalog lacks them, and an interpolation matches only a key that differs at its format specifiers. Then the whole
# check on a fixture tree: red as an implicit member fails, and so does an allowed line whose file or offender is gone.

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/sources"
failures=0

cat > "$WORK/sources/Fixture.swift" <<'SWIFT'
import SwiftUI

struct Fixture: View {
    let name: String
    let count: Int

    var body: some View {
        Text("Plain words")
        Text("Hello \(name)")
        Text(String(localized: "\(count) CPUs"))
    }
}
SWIFT

cat > "$WORK/full.xcstrings" <<'JSON'
{
  "sourceLanguage" : "en",
  "strings" : {
    "%lld CPUs" : {
      "localizations" : {
        "en" : {
          "variations" : {
            "plural" : {
              "one" : { "stringUnit" : { "state" : "translated", "value" : "%lld CPU" } },
              "other" : { "stringUnit" : { "state" : "translated", "value" : "%lld CPUs" } }
            }
          }
        }
      }
    },
    "Hello %@" : {},
    "Plain words" : {}
  },
  "version" : "1.0"
}
JSON

# catalog <name> <jq filter>: the full catalog changed by the filter.
catalog() {
    jq "$2" "$WORK/full.xcstrings" > "$WORK/$1.xcstrings"
    echo "$WORK/$1.xcstrings"
}

passes() {
    local output
    if ! output="$("$SCRIPTS/../check/check-interface.sh" --catalog "$WORK/sources" "$1" 2>&1)"; then
        echo "FAIL: refused $1: $output"
        failures=$((failures + 1))
    fi
}

# fails <catalog> <missing key>
fails() {
    local output
    if output="$("$SCRIPTS/../check/check-interface.sh" --catalog "$WORK/sources" "$1" 2>&1)" ||
        ! grep -qxF "  $2" <<< "$output"; then
        echo "FAIL: $1 passed or did not name '$2': $output"
        failures=$((failures + 1))
    fi
}

passes "$WORK/full.xcstrings"
fails "$(catalog plain 'del(.strings["Plain words"])')" "Plain words"
fails "$(catalog interpolated 'del(.strings["Hello %@"])')" "Hello %arg"
fails "$(catalog plural 'del(.strings["%lld CPUs"])')" "%arg CPUs"
fails "$(catalog other-words '.strings["Hello there %@"] = {} | del(.strings["Hello %@"])')" "Hello %arg"

# A tree with the check's folders, empty catalogs and an empty allow list; Swift files with no string to extract.
TREE="$WORK/tree"
INTERFACE="$TREE/Packages/OSMatesKit/Sources/OSMatesInterface"
mkdir -p "$TREE/scripts/check/check-interface/allow" "$TREE/OSMates" "$TREE/OSMatesWorker" "$INTERFACE/Resources"
cp "$SCRIPTS/../check/check-interface.sh" "$TREE/scripts/check/"
cp "$SCRIPTS/../check/check-interface/catalog-keys.py" "$TREE/scripts/check/check-interface/"
for catalog in "$TREE/OSMates" "$TREE/OSMatesWorker" "$INTERFACE/Resources"; do
    echo '{ "sourceLanguage" : "en", "strings" : {}, "version" : "1.0" }' > "$catalog/Localizable.xcstrings"
done
cat > "$TREE/OSMates/Plain.swift" <<'SWIFT'
import AppKit

let tint = NSColor.labelColor
SWIFT

# tree <allow list> [<file> <line>]: the allow list and one more Swift file in the app's folder, the tree otherwise
# as above.
tree() {
    rm -f "$TREE/OSMates/Extra.swift"
    printf '%s' "$1" > "$TREE/scripts/check/check-interface/allow/permanent.txt"
    if [[ $# -eq 3 ]]; then
        printf 'import AppKit\n\n%s\n' "$3" > "$TREE/OSMates/$2"
    fi
}

# tree_passes <case>
tree_passes() {
    local output
    if ! output="$("$TREE/scripts/check/check-interface.sh" 2>&1)"; then
        echo "FAIL: $1 was refused: $output"
        failures=$((failures + 1))
    fi
}

# tree_fails <case> <words the failure says>
tree_fails() {
    local output
    if output="$("$TREE/scripts/check/check-interface.sh" 2>&1)" || ! grep -qF "$2" <<< "$output"; then
        echo "FAIL: $1 passed or did not say '$2': $output"
        failures=$((failures + 1))
    fi
}

tree ""
tree_passes "a tree with no offender"
tree "" Extra.swift 'func tint(_ isOn: Bool) -> NSColor { isOn ? .systemRed : .labelColor }'
tree_fails "red as an implicit member" "OSMates/Extra.swift:3:"
tree_fails "an offender points to the interface rules" "docs/development/conventions.md#interface-conventions"
tree "OSMates/Extra.swift red" Extra.swift 'func tint(_ isOn: Bool) -> NSColor { isOn ? .systemRed : .labelColor }'
tree_passes "an allowed offender"
tree "OSMates/Gone.swift red"
tree_fails "an allowed line for a file that is gone" "OSMates/Gone.swift red  [no such file]"
tree "OSMates/Plain.swift shadow"
tree_fails "an allowed line for an offender that is gone" "OSMates/Plain.swift shadow  [no such offender left]"

if [[ $failures -gt 0 ]]; then
    exit 1
fi
echo "check-interface.sh: all cases passed."
