# Usage: python3 -I scripts/check/check-schemas.py docs/reference
# Checks the published schemas under <reference>/schemas (ADR-0130): each is JSON Schema 2020-12 by jsonschema's
# meta-schema check, says so in $schema, has the $id of the URL osmates.com serves it at, refers only to definitions in
# its own $defs, and allows null nowhere. Every schema path api.json names exists.

import json
import sys
from pathlib import Path

DIALECT = "https://json-schema.org/draft/2020-12/schema"
SITE = "https://osmates.com/schemas/"


def nodes(value, path="#"):
    if isinstance(value, dict):
        yield path, value
        for key, child in value.items():
            yield from nodes(child, f"{path}/{key}")
    elif isinstance(value, list):
        for index, child in enumerate(value):
            yield from nodes(child, f"{path}/{index}")


def problems_of(schema, relative):
    found = []
    if schema.get("$schema") != DIALECT:
        found.append(f"$schema is not {DIALECT}")
    if schema.get("$id") != SITE + relative:
        found.append(f"$id is not {SITE + relative}")
    definitions = schema.get("$defs", {})
    for path, node in nodes(schema):
        ref = node.get("$ref")
        if isinstance(ref, str):
            name = ref[len("#/$defs/"):]
            if not ref.startswith("#/$defs/") or "/" in name or name not in definitions:
                found.append(f"{path}: $ref {ref} is not one of its own $defs")
        kinds = node.get("type")
        if kinds == "null" or (isinstance(kinds, list) and "null" in kinds):
            found.append(f"{path}: allows null")
        if "const" in node and node["const"] is None:
            found.append(f"{path}: allows null")
        if isinstance(node.get("enum"), list) and None in node["enum"]:
            found.append(f"{path}: allows null")
    return found


def named_paths(value):
    if isinstance(value, dict):
        for child in value.values():
            yield from named_paths(child)
    elif isinstance(value, list):
        for child in value:
            yield from named_paths(child)
    elif isinstance(value, str) and value.startswith("schemas/") and value.endswith(".json"):
        yield value


def main(arguments):
    if len(arguments) != 1:
        print("usage: check-schemas.py <reference folder>", file=sys.stderr)
        return 64
    try:
        from jsonschema import Draft202012Validator
        from jsonschema.exceptions import SchemaError
    except ImportError:
        print("error: jsonschema is missing; install scripts/check/jsonschema-requirements.txt", file=sys.stderr)
        return 1
    reference = Path(arguments[0])
    folder = reference / "schemas"
    files = sorted(folder.rglob("*.json"))
    problems = []
    if not files:
        problems.append(f"{folder} holds no schema")
    for file in files:
        relative = file.relative_to(folder).as_posix()
        try:
            schema = json.loads(file.read_text(encoding="utf-8"))
        except ValueError as error:
            problems.append(f"{relative}: not JSON: {error}")
            continue
        try:
            Draft202012Validator.check_schema(schema)
        except SchemaError as error:
            problems.append(f"{relative}: not JSON Schema 2020-12: {error.message}")
        problems += [f"{relative}: {problem}" for problem in problems_of(schema, relative)]
    index = json.loads((reference / "api.json").read_text(encoding="utf-8"))
    for path in sorted(set(named_paths(index))):
        if not (reference / path).is_file():
            problems.append(f"api.json names {path}, which is missing")
    for problem in problems:
        print(f"error: {problem}")
    print(f"Checked {len(files)} schemas: {len(problems)} problems.")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
