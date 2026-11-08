# Usage: python3 -I scripts/check/check-interface/catalog-keys.py <extracted.xcstrings> <catalog.xcstrings>
# Prints each key of the extracted catalog that the String Catalog lacks and exits 1 if there is one. An interpolation
# whose type the lightweight extraction cannot tell is %arg, which stands for any format specifier the build writes:
# "%arg CPUs" is in a catalog that has "%lld CPUs", plural or not.

import json
import re
import sys

ARGUMENT = "%arg"
SPECIFIER = r"%(?:[0-9]+\$)?(?:@|(?:hh|h|ll|l|q|z|t|j)?[diouxX]|l?[aAeEfFgG]|[cCsSp])"


def keys(path):
    with open(path, encoding="utf-8") as file:
        return set(json.load(file).get("strings", {}))


def main(extracted, catalog):
    known = keys(catalog)
    missing = []
    for key in sorted(keys(extracted)):
        if ARGUMENT not in key:
            found = key in known
        else:
            pattern = re.compile(SPECIFIER.join(re.escape(part) for part in key.split(ARGUMENT)))
            found = any(pattern.fullmatch(candidate) for candidate in known)
        if not found:
            missing.append(key)
    for key in missing:
        print(key)
    return 1 if missing else 0


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print(f"usage: {sys.argv[0]} <extracted.xcstrings> <catalog.xcstrings>", file=sys.stderr)
        sys.exit(64)
    sys.exit(main(sys.argv[1], sys.argv[2]))
