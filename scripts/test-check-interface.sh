#!/usr/bin/env bash
set -euo pipefail

# Checks check-interface.sh --catalog on a fixture: a plain key, an interpolation and a plural each fail when the
# catalog lacks them, and an interpolation matches only a key that differs at its format specifiers.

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
    if ! output="$("$SCRIPTS/check-interface.sh" --catalog "$WORK/sources" "$1" 2>&1)"; then
        echo "FAIL: refused $1: $output"
        failures=$((failures + 1))
    fi
}

# fails <catalog> <missing key>
fails() {
    local output
    if output="$("$SCRIPTS/check-interface.sh" --catalog "$WORK/sources" "$1" 2>&1)" ||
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

if [[ $failures -gt 0 ]]; then
    exit 1
fi
echo "check-interface.sh --catalog: all cases passed."
