#!/usr/bin/env bash
set -euo pipefail

# Usage: docs-style.sh [--strict] [page.md ...]
# What docs/development/docs.md rules out of docs/guide that a search can find, outside code spans and fenced code.
# Prints each hit as path:line: rule: text and exits 0; --strict exits 1 when anything is found.

export LC_ALL=C

strict=0
pages=()
for argument in "$@"; do
    if [[ "$argument" == --strict ]]; then strict=1; else pages+=("$argument"); fi
done
if ((${#pages[@]} == 0)); then
    cd "$(dirname "$0")/../.."
    pages=(docs/guide/*.md)
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

awk '
    FNR == 1 { fenced = 0 }
    /^[[:space:]]*(```|~~~)/ { fenced = !fenced; next }
    fenced { next }
    {
        line = $0
        gsub(/`[^`]*`/, "", line)
        gsub(/\]\([^)]*\)/, "]", line)
        print FILENAME ":" FNR ":" line
    }
' "${pages[@]}" > "$work/prose"
# Labels in bold are quoted as the app shows them.
sed -E 's/\*\*[^*]*\*\*//g' "$work/prose" > "$work/plain"

# Characters as UTF-8 bytes, since grep runs in the C locale.
c() { printf "$@"; }
L='^[^:]+:[0-9]+:'
W="${L}(.*[^[:alnum:]_-])?"
Z='([^[:alnum:]_-]|$)'

hits=0
# rule <name> <prose|plain> <-i or ""> <pattern> [pattern of lines to leave out]
rule() {
    local found
    found="$(grep -E $3 -e "$4" "$work/$2" | { if [[ -n "${5:-}" ]]; then grep -vE -e "$5"; else cat; fi; } || true)"
    [[ -z "$found" ]] && return 0
    hits=$((hits + $(printf '%s\n' "$found" | wc -l)))
    printf '%s\n' "$found" | sed -E "s/^([^:]+:[0-9]+):/\1: $1: /"
}

rule em-dash prose "" "${L}.*$(c '\342\200\224')"
rule en-dash prose "" "${L}.*$(c '\342\200\223')"
rule separator prose "" "${L}.*($(c '\302\267')|$(c '\342\200\242')|$(c '\342\200\272')|$(c '\302\273')|$(c '\342')[$(c '\224\225')])"
rule arrow prose "" "${L}.*($(c '\342\206')[$(c '\220-\277')]|$(c '\342\207')[$(c '\200-\246\250-\277')]|$(c '\342\237')[$(c '\260-\277')])" \
    '^([^:]*/)?keyboard\.md:'
rule symbol prose "" "${L}.*($(c '\360\237')|$(c '\342')[$(c '\230-\236\254\255')]|$(c '\342\211\210'))"
rule ellipsis prose "" "${L}(.*[^./])?(\.\.\.|$(c '\342\200\246'))"
rule key-symbol prose "" "${L}.*($(c '\342\214\230')|$(c '\342\214\245')|$(c '\342\207\247')|$(c '\342\214\203'))" \
    '^([^:]*/)?keyboard\.md:'
rule curly-quote plain "" "${L}.*($(c '\342\200')[$(c '\230\231\234\235')])"
rule key-name prose "" "${W}(Cmd|Command\+|Option\+|Control\+|Ctrl-[[:alnum:]])"
rule menu-path prose "" '\*\* ?> ?\*\*'
rule callout prose "" "${L}[[:space:]]*>[[:space:]]*\[!"
rule bold-label prose "" "${L}[[:space:]]*(([-*+]|[0-9]+\.)[[:space:]]+)?\*\*[^*]+(:\*\*|\*\*:)"
rule heading-end prose "" "${L}#+ .*[.!:][[:space:]]*$"
rule heading-how-to prose -i "${L}#+ how to "
rule heading-ing prose "" "${L}#+ [A-Z][a-z]+ing( |$)" "${L}#+ (Nothing|Something|Everything|Anything|String|Thing|Bring|Spring|Warning)( |$)"
rule you-can prose "" "(${L}[[:space:]]*(([-*+]|[0-9]+\.)[[:space:]]+)?|[.!?:] )You can [a-z]"
rule filler plain -i "${W}(simply|easily|basically|please|note that|in order to|and/or|e\.g\.|i\.e\.|lets you|allows you to|enables you to|helps you|it's worth noting)${Z}"
rule ai-word plain -i "${W}(additionally|aligns? with|boasts?|bolster(s|ed)?|comprehensive|crucial|deep dive|delv(e|es|ed|ing)|dive into|effortless(ly)?|elevate|embark|empower(s)?|enhanc(e|es|ing)|ever-evolving|facilitate|foster(s|ing)?|furthermore|game-chang(er|ing)|garner|groundbreaking|interplay|intricac(y|ies)|intricate|intuitive|leverag(e|es|ing)|meticulous(ly)?|moreover|multifaceted|notably|pivotal|powerful|realm|robust|seamless(ly)?|showcas(e|es|ing)|streamlined|supercharge|tapestry|testament|underscor(e|es|ing)|unleash|utiliz(e|es|ing)|vibrant|blazing|lightning-fast|cutting-edge|state-of-the-art|best-in-class|world-class|out of the box|at your fingertips|peace of mind)${Z}"
rule not-just prose -i "${W}not (just|only|merely)${Z}"
rule whether-youre prose -i "${W}whether you're${Z}"
rule ing-tail prose -i ", (highlighting|underscoring|emphasizing|showcasing|ensuring|reflecting|symbolizing|fostering|cementing|solidifying|paving|making it|giving you|letting you|allowing you|enabling you)${Z}"
rule summary prose "" "(${L}|[.!?] )(In (summary|conclusion|short)|Overall|Ultimately|To sum up)[ ,]"
rule chat prose -i "${W}(here's (what|how|why)|let's|great question|i hope this helps|feel free to)${Z}" "Let's Encrypt"
rule reveal prose -i "${W}the (result|catch|answer|kicker|best part|twist|good news)\?"
rule slogan prose "" "(${L}|[[:space:]])([A-Z][[:alnum:]']*( [[:alnum:]']+)?\. ){1,2}[A-Z][[:alnum:]']*( [[:alnum:]']+)?\.([[:space:]]|$)"
rule exclamation prose "" "${L}.*[[:alnum:]]!([[:space:]]|$)"
rule spaced-hyphen prose "" "${L}.*[[:alnum:],] - [[:alnum:]]"
rule term plain "" "${W}(VMs?|own engine|Virtualization\.framework|Virtualization framework|osmatesd|[Dd]aemon)${Z}" "VM Generation ID"
rule virtual-machine plain -i "${W}virtual machines?${Z}" '^([^:]*/)?(index|engines)\.md:'

if ((hits > 0)); then
    echo "docs-style: $hits hits" >&2
    if ((strict)); then
        exit 1
    fi
fi
