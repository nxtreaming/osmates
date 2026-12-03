#!/bin/sh
# The engine's revision: the SHA-256 over the sorted paths and contents of the engine's sources, the domain files whose
# types its saved state holds, and the script that builds libtpms (ADR-0093 point 12). Before 1.0 a saved state of
# another revision is another format. `engine-revision.sh [root]` prints it; `--write <Info.plist> [root]` writes it
# into a built Info.plist as OSMatesEngineRevision.
set -eu

write=
if [ "${1:-}" = "--write" ]; then
	write=$2
	shift 2
fi
root=${1:-$(cd "$(dirname "$0")/../.." && pwd)}
cd "$root"

inputs="Packages/OSMatesKit/Sources/OSMatesHypervisor
Packages/OSMatesKit/Sources/OSMatesTPM
Packages/OSMatesKit/Sources/OSMatesFUSE
Packages/OSMatesCore/Sources/OSMatesDomain/Display.swift
Packages/OSMatesCore/Sources/OSMatesDomain/MachineGeneration.swift
scripts/build/build-libtpms.sh"

# A file's path and its own SHA-256 on one line each, in an order that does not depend on the locale.
revision=$(
	for input in $inputs; do
		find "$input" -type f ! -name '.*'
	done | LC_ALL=C sort | while IFS= read -r file; do
		printf '%s\n' "$file"
		shasum -a 256 <"$file" | cut -d ' ' -f 1
	done | shasum -a 256 | cut -d ' ' -f 1
)

if [ -n "$write" ]; then
	/usr/libexec/PlistBuddy -c "Delete :OSMatesEngineRevision" "$write" >/dev/null 2>&1 || true
	/usr/libexec/PlistBuddy -c "Add :OSMatesEngineRevision string $revision" "$write"
else
	echo "$revision"
fi
