#!/bin/sh
# check-schemas.py over docs/reference, with jsonschema at the versions jsonschema-requirements.txt pins, installed as
# wheels checked by their SHA-256 into .build/schemas, again only after the requirements change (ADR-0130).
set -eu

cd "$(dirname "$0")/../.."
requirements=scripts/check/jsonschema-requirements.txt
venv=.build/schemas
if ! cmp -s "$requirements" "$venv/requirements.txt"; then
    interpreter=
    for candidate in python3 python3.14 python3.13 python3.12 python3.11; do
        if command -v "$candidate" >/dev/null 2>&1 &&
            "$candidate" -c 'import sys; sys.exit(not (3, 11) <= sys.version_info[:2] <= (3, 14))' 2>/dev/null; then
            interpreter=$(command -v "$candidate")
            break
        fi
    done
    if [ -z "$interpreter" ]; then
        echo "check-schemas: needs CPython 3.11 to 3.14 on the PATH, such as Homebrew's: brew install python@3.14" >&2
        exit 1
    fi
    rm -rf "$venv"
    "$interpreter" -m venv "$venv"
    "$venv/bin/pip" install --quiet --disable-pip-version-check --require-hashes --only-binary=:all: --no-deps \
        -r "$requirements"
    "$venv/bin/pip" check --disable-pip-version-check
    cp "$requirements" "$venv/requirements.txt"
fi
"$venv/bin/python" -I scripts/check/check-schemas.py docs/reference
