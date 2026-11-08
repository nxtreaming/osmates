# Usage: python3 -I scripts/test/accented-strings.py <Localizable.xcstrings> <bundle>
# Writes <bundle>, a resource bundle holding the catalog's source-language strings with every letter accented, which
# `make screenshots` draws from with OSMATES_PSEUDOLANGUAGE=accented. Foundation's NSAccentuateLocalizedStrings accents
# the letters of %lld too, so a number draws as text and a %@ after it reads the number as an object and crashes; here
# each format specifier, %#@name@ and markdown link target stays as written.

import json
import plistlib
import re
import sys
from pathlib import Path

LETTERS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
# Marks above every capital and some small letters and below others, so a text cut at its top or bottom shows.
ACCENTED = (
    "ÅḂÇḊÉḞĜĤÎĴĶĻṀ"
    "ÑÖṖǪŔŠŢÜṼŴẊÝŽ"
    "åḃçḍéḟĝĥîĵķļṁ"
    "ñöṗǫŕšţüṽŵẋýž"
)
ACCENTS = str.maketrans(LETTERS, ACCENTED)

KEPT = re.compile(
    r"%#@\w+@"
    r"|%(?:\d+\$)?[-+ #0']*(?:\d+|\*)?(?:\.(?:\d+|\*))?(?:hh|h|ll|l|q|L|z|t|j)?[@dDiuUxXoOfFeEgGcCsSpaA%]"
    r"|\]\([^)]*\)"
)
NUMBER = re.compile(r"%(?:\d+\$)?(hh|h|ll|l|q|z|t|j)?([dDiuUxXoO])")


def accented(text):
    parts = []
    start = 0
    for kept in KEPT.finditer(text):
        parts.append(text[start : kept.start()].translate(ACCENTS))
        parts.append(kept.group())
        start = kept.end()
    parts.append(text[start:].translate(ACCENTS))
    return "".join(parts)


def plural(key, forms):
    number = NUMBER.search(forms.get("other", {}).get("stringUnit", {}).get("value", ""))
    if number is None:
        sys.exit(f"{key}: its plural has no number in other")
    rule = {
        "NSStringFormatSpecTypeKey": "NSStringPluralRuleType",
        "NSStringFormatValueTypeKey": (number.group(1) or "") + number.group(2),
    }
    rule.update({form: accented(unit["stringUnit"]["value"]) for form, unit in forms.items()})
    return {"NSStringLocalizedFormatKey": "%#@value@", "value": rule}


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: accented-strings.py <Localizable.xcstrings> <bundle>")
    catalog = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    bundle = Path(sys.argv[2])
    source = catalog["sourceLanguage"]
    strings = {}
    plurals = {}
    for key, entry in catalog["strings"].items():
        localization = entry.get("localizations", {}).get(source, {})
        variations = localization.get("variations")
        if "substitutions" in localization or (variations is not None and set(variations) != {"plural"}):
            sys.exit(f"{key}: only plural variations are drawn accented")
        if variations is not None:
            plurals[key] = plural(key, variations["plural"])
        else:
            strings[key] = accented(localization.get("stringUnit", {}).get("value", key))
    folder = bundle / "Contents" / "Resources" / f"{source}.lproj"
    folder.mkdir(parents=True, exist_ok=True)
    information = {
        "CFBundleDevelopmentRegion": source,
        "CFBundleIdentifier": f"osmates.screenshots.{bundle.stem}",
        "CFBundleName": bundle.stem,
        "CFBundlePackageType": "BNDL",
    }
    with open(bundle / "Contents" / "Info.plist", "wb") as file:
        plistlib.dump(information, file)
    with open(folder / "Localizable.strings", "wb") as file:
        plistlib.dump(strings, file, fmt=plistlib.FMT_BINARY)
    with open(folder / "Localizable.stringsdict", "wb") as file:
        plistlib.dump(plurals, file)
    print(f"{len(strings)} strings and {len(plurals)} plurals accented in {bundle}")


main()
