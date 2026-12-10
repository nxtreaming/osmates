#!/usr/bin/env bash
set -euo pipefail

# Usage: check-interface.sh [--list | --catalog <sources> <catalog>]
# The interface conventions in docs/development/conventions.md that a search can check: no homemade decoration,
# fixed radius or geometry, dash or middle dot in a string, or status word outside OSMatesInterface in the app's,
# worker's and shared views, and no key used in code that its String Catalog lacks. The system's concentric shapes and
# the glass APIs pass: a search can't tell a control from content, so review holds where glass goes. A measured
# exception is allowed one line in scripts/check/check-interface/allowed.txt; any other offender fails, and so does an
# allowed line whose file or offender is gone. `--list` prints every offender in the allow list's form and checks
# nothing; `--catalog` checks only that the catalog has the keys of the Swift files under <sources>.

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
INTERFACE=Packages/OSMatesKit/Sources/OSMatesInterface
ALLOWED=scripts/check/check-interface/allowed.txt
VIEWS=(OSMates OSMatesWorker "$INTERFACE")
TARGETS=(OSMates OSMatesWorker)

# U+2014 and U+00B7 in UTF-8.
DASH="$(printf '\342\200\224')"
DOT="$(printf '\302\267')"

# A rule's name, where it looks, and what it finds on a line that is not a comment.
RULES=(
    # Also as an implicit member, as in `isOn ? .systemRed : .labelColor`.
    red all '(^|[^[:alnum:]_.])\.(systemRed|red)\b|Color\.red|NSColor\.(systemRed|red)\b'
    color-literal all 'Color\(red:|NSColor\((calibrated|device|srgb)?[Rr]ed:|NSColor\(calibratedHue:'
    rounded-rectangle all 'RoundedRectangle\('
    capsule all 'Capsule\('
    # A number for a corner in any API, but a concentric corner's minimum.
    corner-radius all 'cornerRadi(us|i)|(Leading|Trailing)Radius|roundedRectangle\(radius:|[Cc]orners?: *(\.fixed\(|[0-9])|[Rr]adius: *\.fixed\(|NSViewCornerRadius\.fixed'
    shadow all '\.shadow\(|NSShadow|shadowOpacity|shadowRadius'
    gradient all '(Linear|Radial|Angular|Elliptical|Mesh)Gradient|NSGradient|CAGradientLayer|\.gradient\b'
    blur all '\.blur\('
    fixed-font all '\.font\(\.system\(size:|[sS]ystemFont\(ofSize: *[0-9]'
    fixed-width all '\.frame\(width: *[0-9]'
    em-dash all "\"[^\"]*$DASH"
    middle-dot all "\"[^\"]*$DOT"
    status-word targets '"(Running|Stopped|Suspended|Shutting Down|Waiting to Start|Creation Stopped|Starting|Paused|Failed)"'
)

offenders() {
    for ((i = 0; i < ${#RULES[@]}; i += 3)); do
        local rule="${RULES[i]}" pattern="${RULES[i + 2]}" folders=()
        if [[ "${RULES[i + 1]}" == all ]]; then folders=("${VIEWS[@]}"); else folders=("${TARGETS[@]}"); fi
        grep -rnE --include='*.swift' "$pattern" "${folders[@]}" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' |
            awk -F: -v rule="$rule" '{ print $1 " " rule }' || true
    done | LC_ALL=C sort
}

# Keys the Swift files under a folder use that a catalog lacks, by Xcode's own lightweight extraction, which writes an
# interpolation of a type it can't tell as %arg: catalog-keys.py takes that for any format specifier the build writes.
missing_keys() {
    local sources="$1" catalog="$2" extracted
    extracted="$(mktemp -d "$WORK/extracted.XXXXXX")"
    if ! find "$sources" -name '*.swift' -print0 |
        xargs -0 xcrun xcstringstool extract --modern-localizable-strings --SwiftUI --output-format xcstrings \
            --output-directory "$extracted" > /dev/null; then
        echo "error: no strings extracted from $sources" >&2
        return 1
    fi
    if [[ ! -e "$extracted/Localizable.xcstrings" ]]; then return 0; fi
    local missing
    if ! missing="$(python3 -I "$ROOT/scripts/check/check-interface/catalog-keys.py" "$extracted/Localizable.xcstrings" \
        "$catalog")"; then
        echo "error: $catalog lacks keys its code uses; make build syncs it:" >&2
        printf '%s\n' "$missing" | sed 's/^/  /' >&2
        return 1
    fi
}

if [[ "${1:-}" == --list ]]; then
    offenders
    exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
status=0

if [[ "${1:-}" == --catalog ]]; then
    [[ $# -eq 3 ]] || {
        echo "usage: $0 --catalog <sources> <catalog>" >&2
        exit 64
    }
    missing_keys "$2" "$3" || status=1
    exit $status
fi

offenders > "$WORK/found"
sed -e 's/#.*//' -e 's/[[:space:]]*$//' "$ALLOWED" | { grep -v '^$' || true; } | LC_ALL=C sort > "$WORK/allowed"
# Each allowed line covers one occurrence: a second one in the same file fails.
LC_ALL=C comm -23 "$WORK/found" "$WORK/allowed" > "$WORK/new"
if [[ -s "$WORK/new" ]]; then
    echo "error: interface conventions broken (docs/development/conventions.md#interface-conventions):" >&2
    while read -r file rule; do
        grep -nE "$(for ((i = 0; i < ${#RULES[@]}; i += 3)); do
            [[ "${RULES[i]}" == "$rule" ]] && printf '%s' "${RULES[i + 2]}"
        done)" "$file" | grep -vE '^[0-9]+:[[:space:]]*//' | sed "s|^|  $file:|; s|$|  [$rule]|" >&2
    done < <(LC_ALL=C sort -u "$WORK/new")
    status=1
fi
# An allowed line nothing matches would let the next such offender in its file pass unseen.
LC_ALL=C comm -13 "$WORK/found" "$WORK/allowed" > "$WORK/stale"
if [[ -s "$WORK/stale" ]]; then
    echo "error: $ALLOWED allows what is gone; delete these lines:" >&2
    while read -r file rule; do
        if [[ -e "$file" ]]; then
            echo "  $file $rule  [no such offender left]" >&2
        else
            echo "  $file $rule  [no such file]" >&2
        fi
    done < "$WORK/stale"
    status=1
fi

CATALOGS=(
    OSMates OSMates/Localizable.xcstrings
    OSMatesWorker OSMatesWorker/Localizable.xcstrings
    OSMatesAppLauncher OSMatesAppLauncher/Localizable.xcstrings
    "$INTERFACE" "$INTERFACE/Resources/Localizable.xcstrings"
)
for ((i = 0; i < ${#CATALOGS[@]}; i += 2)); do
    missing_keys "${CATALOGS[i]}" "${CATALOGS[i + 1]}" || status=1
done

exit $status
