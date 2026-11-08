#!/bin/sh
# Renders the screenshot suites with optional accented catalogs (ADR-0047).
set -e

rm -rf $SCREENSHOTS $ACCENTED_BUNDLES
mkdir -p $SCREENSHOTS
test -d $APP || echo "No $APP: the shots show the generic app icon; make build first for OSMates' own."
if [ -n "$ACCENTED" ]; then
    python3 -I scripts/test/accented-strings.py \
        $PACKAGE/Sources/OSMatesInterface/Resources/Localizable.xcstrings \
        $ACCENTED_BUNDLES/OSMatesKit_OSMatesInterface.bundle
fi
"$@"
echo "Screenshots in $SCREENSHOTS"
