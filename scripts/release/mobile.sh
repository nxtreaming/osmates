#!/usr/bin/env bash
set -euo pipefail

# Usage: mobile.sh build [--dry-run] <build number>   archives the iPhone and iPad app and exports it for the App Store
#        mobile.sh validate                           has App Store Connect check the export, and uploads nothing
#        mobile.sh upload                             uploads the export to App Store Connect
# A dry run archives unsigned, without a certificate or a profile, checks the archive and exports nothing. The version
# is MARKETING_VERSION. App Store Connect takes a build number once for each version (ADR-0281).
# Each program's App Store profile is named "OSMates App Store <its bundle ID>". validate and upload read a team API key
# from APP_STORE_API_KEY_PATH, APP_STORE_API_KEY_ID and APP_STORE_API_ISSUER_ID.

# For ROOT, TEAM, die, setting, check_tree, plist_is, architectures_of and entitlements_of.
# shellcheck source=scripts/release/release.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/release.sh"

MOBILE_OUT="$ROOT/.build/release/mobile"
MOBILE_ARCHIVE="$MOBILE_OUT/OSMates.xcarchive"
MOBILE_IPA="$MOBILE_OUT/export/OSMates.ipa"
MOBILE_DERIVED="$ROOT/.build/mobile"
MOBILE_PROFILE="OSMates App Store"
MOBILE_CONTAINER=iCloud.com.osmates.OSMates
MOBILE_GROUP=group.com.osmates.OSMates
# What check_tree takes from the commit alone.
BUILD_INPUTS=('OSMatesMobile*' 'OSMatesWatch*' Icon OSMates.xcodeproj Packages Configs scripts ThirdParty)

# The app and each program inside it: extensions, an Apple Watch app and its extensions.
mobile_bundles() {
    find "$1" -type d \( -name '*.app' -o -name '*.appex' \) | LC_ALL=C sort
}

plist_value() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true
}

mobile_archive() {
    local config=MobileRelease signing=()
    [[ -z "$DRY_RUN" ]] || config=MobileDevice signing=(CODE_SIGNING_ALLOWED=NO)
    xcodebuild archive -skipPackagePluginValidation -project "$ROOT/OSMates.xcodeproj" -scheme OSMatesMobile -configuration Release \
        -destination "generic/platform=iOS" -derivedDataPath "$MOBILE_DERIVED" -archivePath "$MOBILE_ARCHIVE" \
        -xcconfig "$ROOT/Configs/$config.xcconfig" \
        -onlyUsePackageVersionsFromResolvedFile OSMATES_MOBILE_ICLOUD=YES CURRENT_PROJECT_VERSION="$BUILD" \
        ${signing[@]+"${signing[@]}"} -quiet
}

mobile_export_options() {
    local bundle id
    cp "$ROOT/Configs/MobileExportOptions.plist" "$1"
    /usr/libexec/PlistBuddy -c "Add :provisioningProfiles dict" "$1"
    while IFS= read -r bundle; do
        id="$(plist_value "$bundle/Info.plist" CFBundleIdentifier)"
        /usr/libexec/PlistBuddy -c "Add :provisioningProfiles:$id string '$MOBILE_PROFILE $id'" "$1"
    done < <(mobile_bundles "$2")
}

# What App Store Connect can't know: a build without the container has no notifications, one without the group has empty
# widgets, and neither says so.
check_mobile_bundles() {
    local app="$1" bundle name program slices want
    [[ "$(plist_value "$app/Info.plist" OSMatesCloudContainer)" == "$MOBILE_CONTAINER" ]] ||
        die "the app's OSMatesCloudContainer is not $MOBILE_CONTAINER: OSMATES_MOBILE_ICLOUD did not reach the build"
    [[ -n "$(plist_value "$app/Info.plist" ITSAppUsesNonExemptEncryption)" ]] ||
        die "the app has no ITSAppUsesNonExemptEncryption, so App Store Connect would hold each build for an answer"
    while IFS= read -r bundle; do
        name="$(basename "$bundle")"
        plist_is "$bundle/Info.plist" CFBundleShortVersionString "$VERSION"
        plist_is "$bundle/Info.plist" CFBundleVersion "$BUILD"
        plist_is "$bundle/Info.plist" OSMatesAppGroup "$MOBILE_GROUP"
        [[ -f "$bundle/PrivacyInfo.xcprivacy" ]] || die "$name has no PrivacyInfo.xcprivacy"
        # ITSAppUsesNonExemptEncryption is NO because the app's cryptography is the system's alone.
        program="$bundle/$(plist_value "$bundle/Info.plist" CFBundleExecutable)"
        ! grep -q -e CCryptoBoringSSL_ -e 12CryptoExtras "$program" ||
            die "$name links BoringSSL, so its answer about encryption is wrong"
        # Apple Watches that stay on watchOS 26 run arm64_32.
        want=arm64
        [[ "$bundle" != "$app/Watch/"* ]] || want="arm64 arm64_32"
        slices="$(architectures_of "$program" | tr ' ' '\n' | LC_ALL=C sort | xargs)"
        [[ "$slices" == "$want" ]] || die "$name holds $slices, not $want"
    done < <(mobile_bundles "$app")
}

# The export writes production over the development values the entitlements files have for Xcode's own builds.
check_mobile_signatures() {
    local app="$1" bundle program arch entitlements wrong want
    while IFS= read -r bundle; do
        program="$bundle/$(plist_value "$bundle/Info.plist" CFBundleExecutable)"
        arch="$(architectures_of "$program" | awk '{ print $1 }')"
        entitlements="$(entitlements_of "$program" "$arch")" && [[ -n "$entitlements" ]] ||
            die "$(basename "$bundle") is not signed with entitlements"
        want="$(jq -cn --arg id "$TEAM.$(plist_value "$bundle/Info.plist" CFBundleIdentifier)" \
            --arg group "$MOBILE_GROUP" '{"application-identifier": $id, "get-task-allow": false,
                "com.apple.security.application-groups": [$group]}')"
        if [[ -n "$(plist_value "$bundle/Info.plist" OSMatesCloudContainer)" ]]; then
            want="$(jq -c --arg container "$MOBILE_CONTAINER" '. + {
                "com.apple.developer.icloud-container-environment": "Production",
                "com.apple.developer.icloud-container-identifiers": [$container],
                "com.apple.developer.icloud-services": ["CloudKit"]}' <<<"$want")"
        fi
        [[ "$bundle" != "$app" ]] || want="$(jq -c '. + {"aps-environment": "production",
            "com.apple.developer.usernotifications.time-sensitive": true}' <<<"$want")"
        wrong="$(jq -r --argjson want "$want" '. as $have | $want | to_entries[]
            | select((if .key == "get-task-allow" then $have[.key] // false else $have[.key] end) != .value)
            | "\(.key) \($have[.key])"' <<<"$entitlements" | tr '\n' ',' | sed 's/,$//')"
        [[ -z "$wrong" ]] || die "$(basename "$bundle") is signed with the wrong $wrong"
    done < <(mobile_bundles "$app")
}

build_mobile() {
    BUILD="$1"
    VERSION="$(setting MARKETING_VERSION)"
    [[ "$BUILD" =~ ^[1-9][0-9]{0,8}$ ]] || die "the build number is '$BUILD', not a whole number from 1 on"
    [[ -n "$DRY_RUN" ]] || check_tree
    rm -rf "$MOBILE_OUT"
    mkdir -p "$MOBILE_OUT"
    mobile_archive
    check_mobile_bundles "$MOBILE_ARCHIVE/Products/Applications/OSMates.app"
    if [[ -n "$DRY_RUN" ]]; then
        echo "OSMates $VERSION ($BUILD) archives for the App Store. Nothing was signed or exported."
        return
    fi
    mobile_export_options "$MOBILE_OUT/ExportOptions.plist" "$MOBILE_ARCHIVE/Products/Applications/OSMates.app"
    xcodebuild -exportArchive -archivePath "$MOBILE_ARCHIVE" -exportOptionsPlist "$MOBILE_OUT/ExportOptions.plist" \
        -exportPath "$MOBILE_OUT/export" -quiet
    ditto -x -k "$MOBILE_IPA" "$MOBILE_OUT/ipa"
    check_mobile_bundles "$MOBILE_OUT/ipa/Payload/OSMates.app"
    check_mobile_signatures "$MOBILE_OUT/ipa/Payload/OSMates.app"
    echo "OSMates $VERSION ($BUILD) is $MOBILE_IPA."
}

app_store() {
    [[ -f "$MOBILE_IPA" ]] || die "$MOBILE_IPA is missing: run mobile.sh build <build number> first"
    [[ -n "${APP_STORE_API_KEY_PATH:-}" && -n "${APP_STORE_API_KEY_ID:-}" && -n "${APP_STORE_API_ISSUER_ID:-}" ]] ||
        die "set APP_STORE_API_KEY_PATH, APP_STORE_API_KEY_ID and APP_STORE_API_ISSUER_ID to a team API key"
    xcrun altool "$1" "$MOBILE_IPA" --api-key "$APP_STORE_API_KEY_ID" --api-issuer "$APP_STORE_API_ISSUER_ID" \
        --p8-file-path "$APP_STORE_API_KEY_PATH"
}

mobile_usage() {
    echo "usage: $0 build [--dry-run] <build number> | validate | upload" >&2
    exit 64
}

mobile() {
    local command="${1:-}"
    [[ $# -eq 0 ]] || shift
    if [[ "$command" == build && "${1:-}" == --dry-run ]]; then
        DRY_RUN=1
        shift
    fi
    case "$command $#" in
    "build 1") build_mobile "$1" ;;
    "validate 0") app_store --validate-app ;;
    "upload 0") app_store --upload-package ;;
    *) mobile_usage ;;
    esac
}

# Sourced, it only defines the steps, for trying one of them.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    mobile "$@"
fi
