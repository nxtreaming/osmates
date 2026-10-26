#!/usr/bin/env bash
set -euo pipefail

# Usage: check-authenticode.sh <unsigned> <signed>
# Exits with 0 when <signed> is the PE32+ image <unsigned> with one Authenticode signature added and nothing else
# changed (ADR-0089). Whether the signature is good is Windows' check, not this one.

if [[ $# -ne 2 ]]; then
    echo "usage: $0 <unsigned> <signed>" >&2
    exit 64
fi
unsigned="$1"
signed="$2"

fail() {
    echo "error: $signed is not $unsigned with a signature: $1" >&2
    exit 1
}

for file in "$unsigned" "$signed"; do
    [[ -f "$file" ]] || {
        echo "error: no file $file" >&2
        exit 1
    }
done

# od reads in the host's byte order, which is little-endian on Apple silicon, as PE is.
u16() { od -An -tu2 -j "$2" -N 2 "$1" | tr -d ' '; }
u32() { od -An -tu4 -j "$2" -N 4 "$1" | tr -d ' '; }
zeros() { [[ -z "$(od -An -tx1 -j "$2" -N "$3" "$1" | tr -d ' 0\n')" ]]; }

size=$(wc -c <"$unsigned" | tr -d ' ')
total=$(wc -c <"$signed" | tr -d ' ')
((size >= 64)) || fail "the unsigned file is too short"
pe=$(u32 "$unsigned" 60)
[[ "$(od -An -tx1 -j "$pe" -N 4 "$unsigned" | tr -d ' ')" == "50450000" ]] || fail "no PE header"
optional=$((pe + 24))
[[ "$(u16 "$unsigned" "$optional")" == 523 ]] || fail "not a PE32+ image"
checksum=$((optional + 64))
directory=$((optional + 144))
((directory + 8 <= size)) || fail "no certificate table entry"
(($(u32 "$unsigned" $((optional + 108))) >= 5)) || fail "no certificate table entry"
[[ "$(u32 "$unsigned" "$directory")" == 0 && "$(u32 "$unsigned" $((directory + 4)))" == 0 ]] ||
    fail "the unsigned file already has a certificate table"

((total >= size)) || fail "it is shorter than the image"
table=$(u32 "$signed" "$directory")
length=$(u32 "$signed" $((directory + 4)))
((table != 0 || length != 0)) || fail "it has no certificate table"
((table >= size && table - size < 8 && table % 8 == 0)) || fail "the table does not follow the image"
((table + length == total)) || fail "the table does not end the file"
((length > 8)) || fail "the table is not one certificate"
padding=$((table - size))
((padding == 0)) || zeros "$signed" "$size" "$padding" || fail "the padding is not zero"

entry=$(u32 "$signed" "$table")
((entry > 8 && ((entry + 7) / 8) * 8 == length)) || fail "the table is not one certificate"
((entry == length)) || zeros "$signed" $((table + entry)) $((length - entry)) || fail "the padding is not zero"
[[ "$(u16 "$signed" $((table + 4)))" == 512 ]] || fail "not WIN_CERT_REVISION_2_0"
[[ "$(u16 "$signed" $((table + 6)))" == 2 ]] || fail "not WIN_CERT_TYPE_PKCS_SIGNED_DATA"

# cmp counts offsets from 1. Only the checksum and the table entry may differ.
while read -r offset _; do
    byte=$((offset - 1))
    (((byte >= checksum && byte < checksum + 4) || (byte >= directory && byte < directory + 8))) ||
        fail "byte $byte differs"
done < <(cmp -l "$unsigned" <(head -c "$size" "$signed") || true)
