#!/usr/bin/env bash
set -euo pipefail

# Usage: sbom.sh prepare
#        sbom.sh write <disk image> <folder>
# A release's SPDX document and the source archives the manifests name, beside its disk image (ADR-0087), whose
# download locations are under OSMATES_DOWNLOADS, the tag's GitHub release, which the release and `make sbom` set
# (ADR-0230).

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/build/python-venv.sh
source "$ROOT/scripts/build/python-venv.sh"
DOWNLOADS="${OSMATES_DOWNLOADS:-}"
WORK="$ROOT/.build/sbom"
TOOL="$WORK/Release/osmates-sbom"
SPDX_TOOLS="$WORK/spdx-tools"
REQUIREMENTS="$ROOT/scripts/build/spdx-tools-requirements.txt"

die() {
    echo "error: $*" >&2
    exit 1
}

field() {
    plutil -extract "$2" raw -o - "$1" 2>/dev/null
}

# osmates-sbom is in no archive, so it is built on its own, with its packages for arm64e but not arm64e.x1 or x86_64,
# as the archive builds them (ADR-0220, ADR-0221).
build_tool() {
    xcodebuild -project "$ROOT/OSMates.xcodeproj" -target OSMatesSBOMTool -configuration Release \
        -onlyUsePackageVersionsFromResolvedFile SYMROOT="$WORK" OBJROOT="$WORK/objects" CODE_SIGNING_ALLOWED=NO \
        EXCLUDED_ARCHS="x86_64 arm64e.x1" -quiet build
}

commit_of() {
    gzip -dc "$1" 2>/dev/null | git get-tar-commit-id || true
}

fetch_sources() {
    mkdir -p "$WORK/sources"
    local manifest name url digest commit archive
    for manifest in "$ROOT"/ThirdParty/*/component.json; do
        name="$(field "$manifest" sourceArchive.name)" || continue
        url="$(field "$manifest" sourceArchive.url)"
        digest="$(field "$manifest" sourceArchive.sha256)"
        commit="$(field "$manifest" sourceArchive.commit)"
        archive="$WORK/sources/$name"
        if ! echo "$digest  $archive" | shasum -a 256 -c -s 2>/dev/null; then
            curl --fail --silent --show-error --location --retry 3 --retry-all-errors \
                --output "$archive.download" "$url"
            echo "$digest  $archive.download" | shasum -a 256 -c -s ||
                die "$url is not the archive whose SHA-256 $manifest names"
            mv "$archive.download" "$archive"
        fi
        [[ "$(commit_of "$archive")" == "$commit" ]] || die "$name is not an archive of commit $commit"
    done
}

validator() {
    pinned_venv "$SPDX_TOOLS" "$REQUIREMENTS" || die "no spdx-tools from $REQUIREMENTS"
    "$SPDX_TOOLS/bin/pyspdxtools" --help >/dev/null || die "pyspdxtools does not start"
}

prepare() {
    build_tool
    fetch_sources
    validator
}

# The document describes the app the disk image carries, read from the image itself.
write() {
    local dmg="$1" folder="$2" mount="$WORK/mount" version document manifest name status=0
    [[ "$DOWNLOADS" == */ ]] || die "set OSMATES_DOWNLOADS to the URL the release's files are under, ending in /"
    prepare
    mkdir -p "$folder" "$mount"
    diskutil image attach --readOnly --nobrowse --mountPoint "$mount" "$dmg" >/dev/null
    version="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$mount/OSMates.app/Contents/Info.plist")" ||
        status=$?
    document="$folder/OSMates-$version.spdx.json"
    if [[ $status -eq 0 ]]; then
        "$TOOL" release --repository "$ROOT" --app "$mount/OSMates.app" --dmg "$dmg" --sources "$WORK/sources" \
            --downloads "$DOWNLOADS" --output "$document" || status=$?
    fi
    diskutil eject "$mount" >/dev/null
    [[ $status -eq 0 ]] || die "no SPDX document for $dmg"
    "$SPDX_TOOLS/bin/pyspdxtools" -i "$document" || die "pyspdxtools finds $document not valid"
    for manifest in "$ROOT"/ThirdParty/*/component.json; do
        if name="$(field "$manifest" sourceArchive.name)"; then
            install -m 0644 "$WORK/sources/$name" "$folder/$name"
        fi
    done
    echo "Wrote $document."
}

case "${1:-}" in
prepare)
    [[ $# -eq 1 ]] || die "usage: $0 prepare | write <disk image> <folder>"
    prepare
    ;;
write)
    [[ $# -eq 3 ]] || die "usage: $0 prepare | write <disk image> <folder>"
    write "$2" "$3"
    ;;
*)
    echo "usage: $0 prepare | write <disk image> <folder>" >&2
    exit 64
    ;;
esac
