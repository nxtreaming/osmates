#!/usr/bin/env bash
# mobile.sh reads the variables its tests set.
# shellcheck disable=SC2034
set -euo pipefail

# Checks mobile.sh and cloudkit.sh without a build, a signature or App Store Connect: an app made of plists stands in
# for the archive, and xcodebuild, xcrun and codesign's answers are functions here (ADR-0281).

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPTS/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
unset APP_STORE_API_KEY_PATH APP_STORE_API_KEY_ID APP_STORE_API_ISSUER_ID CLOUDKIT_MANAGEMENT_TOKEN
failures=0

fail() {
    echo "FAIL: $*"
    failures=$((failures + 1))
}

# step <step...>: one of mobile.sh's, sourced, on the stand-ins.
step() {
    (
        # shellcheck source=scripts/release/mobile.sh
        source "$ROOT/scripts/release/mobile.sh"
        MOBILE_OUT="$WORK/out"
        MOBILE_ARCHIVE="$MOBILE_OUT/OSMates.xcarchive"
        MOBILE_IPA="$MOBILE_OUT/export/OSMates.ipa"
        VERSION=1.2.3
        BUILD=7
        xcodebuild() { printf '%s\n' "$@" >>"$WORK/xcodebuild"; }
        xcrun() { printf '%s\n' "$@" >>"$WORK/xcrun"; }
        architectures_of() { if [[ "$1" == */Watch/* ]]; then echo "${WATCH_SLICES:-arm64_32 arm64}"; else echo arm64; fi; }
        entitlements_of() { cat "$WORK/signed/$(basename "$1").json" 2>/dev/null; }
        "$@"
    )
}

takes() {
    local output
    output="$(step "$@" 2>&1)" || fail "$* was refused: $output"
}

refuses() {
    local reason="$1" output
    shift
    if output="$(step "$@" 2>&1)"; then
        fail "$* was taken"
    elif [[ "$output" != *"$reason"* ]]; then
        fail "$* was refused for another reason: $output"
    fi
}

# bundle <path> <bundle ID> <program> [<container>]
bundle() {
    mkdir -p "$1"
    cp "$ROOT/OSMatesMobile/PrivacyInfo.xcprivacy" "$1/"
    touch "$1/$3"
    jq -n --arg group "$GROUP" --arg id "$2" --arg program "$3" --arg container "${4:-}" '{CFBundleIdentifier: $id,
        CFBundleExecutable: $program, CFBundleShortVersionString: "1.2.3", CFBundleVersion: "7",
        OSMatesAppGroup: $group}
        + if $container == "" then {} else {OSMatesCloudContainer: $container} end' |
        plutil -convert xml1 -o "$1/Info.plist" -
}
APP="$WORK/OSMates.app"
CONTAINER=iCloud.com.osmates.OSMates
GROUP=group.com.osmates.OSMates
bundle "$APP" com.osmates.OSMates.Mobile OSMates "$CONTAINER"
plutil -insert ITSAppUsesNonExemptEncryption -bool NO "$APP/Info.plist"
bundle "$APP/PlugIns/Notifications.appex" com.osmates.OSMates.Mobile.Notifications Notifications "$CONTAINER"
bundle "$APP/PlugIns/Widgets.appex" com.osmates.OSMates.Mobile.Widgets Widgets
bundle "$APP/Watch/Watch.app" com.osmates.OSMates.Mobile.Watch Watch
bundle "$APP/Watch/Watch.app/PlugIns/Complications.appex" com.osmates.OSMates.Mobile.Watch.Complications Complications

# Every program carries the version, the build and a privacy manifest, and the app the container and its answer about
# encryption.
takes check_mobile_bundles "$APP"
# broken <reason> <file in the app> <plutil's arguments...>
broken() {
    local reason="$1" file="$APP/$2"
    shift 2
    cp "$file" "$WORK/whole"
    plutil "$@" "$file"
    refuses "$reason" check_mobile_bundles "$APP"
    cp "$WORK/whole" "$file"
}
broken "OSMATES_MOBILE_ICLOUD did not reach the build" Info.plist -replace OSMatesCloudContainer -string ""
broken "no ITSAppUsesNonExemptEncryption" Info.plist -remove ITSAppUsesNonExemptEncryption
broken "CFBundleVersion is '1.2.3', not '7'" PlugIns/Notifications.appex/Info.plist -replace CFBundleVersion -string 1.2.3
broken "OSMatesAppGroup is ''" PlugIns/Widgets.appex/Info.plist -replace OSMatesAppGroup -string ""
broken "CFBundleShortVersionString is '1.2.2'" Watch/Watch.app/Info.plist -replace CFBundleShortVersionString \
    -string 1.2.2
rm "$APP/Watch/Watch.app/PlugIns/Complications.appex/PrivacyInfo.xcprivacy"
refuses "Complications.appex has no PrivacyInfo.xcprivacy" check_mobile_bundles "$APP"
cp "$ROOT/OSMatesMobile/PrivacyInfo.xcprivacy" "$APP/Watch/Watch.app/PlugIns/Complications.appex/"

WATCH_SLICES=arm64 refuses "Watch.app holds arm64, not arm64 arm64_32" check_mobile_bundles "$APP"

echo _CCryptoBoringSSL_AES_encrypt >"$APP/OSMates"
refuses "OSMates.app links BoringSSL" check_mobile_bundles "$APP"
: >"$APP/OSMates"

# signed <program> <bundle ID> [<more entitlements>]
signed() {
    local more="${3:-}"
    [[ -n "$more" ]] || more='{}'
    mkdir -p "$WORK/signed"
    jq -n --arg id "D7HJ5TFYCU.$2" --arg group "$GROUP" --argjson more "$more" '{"application-identifier": $id,
        "com.apple.security.application-groups": [$group]} + $more' \
        >"$WORK/signed/$1.json"
}
cloud="$(jq -cn --arg container "$CONTAINER" '{"com.apple.developer.icloud-container-environment": "Production",
    "com.apple.developer.icloud-container-identifiers": [$container],
    "com.apple.developer.icloud-services": ["CloudKit"]}')"
whole="$(jq -c '. + {"aps-environment": "production", "get-task-allow": false,
    "com.apple.developer.usernotifications.time-sensitive": true}' <<<"$cloud")"
refuses "OSMates.app is not signed with entitlements" check_mobile_signatures "$APP"
signed OSMates com.osmates.OSMates.Mobile "$whole"
signed Notifications com.osmates.OSMates.Mobile.Notifications "$cloud"
signed Widgets com.osmates.OSMates.Mobile.Widgets
signed Watch com.osmates.OSMates.Mobile.Watch
signed Complications com.osmates.OSMates.Mobile.Watch.Complications
takes check_mobile_signatures "$APP"
for wrong in '"aps-environment": "development"' '"get-task-allow": true' \
    '"com.apple.developer.icloud-container-environment": "Development"' \
    '"com.apple.developer.icloud-container-identifiers": ["iCloud.com.osmates.Other"]'; do
    signed OSMates com.osmates.OSMates.Mobile "$(jq -c ". + {$wrong}" <<<"$whole")"
    refuses "OSMates.app is signed with the wrong $(jq -r 'keys[0]' <<<"{$wrong}")" check_mobile_signatures "$APP"
done
signed OSMates com.osmates.OSMates.Mobile "$whole"
signed Notifications com.osmates.OSMates.Mobile.Notifications
refuses "Notifications.appex is signed with the wrong com.apple.developer.icloud" check_mobile_signatures "$APP"
signed Notifications com.osmates.OSMates.Mobile "$cloud"
refuses "Notifications.appex is signed with the wrong application-identifier" check_mobile_signatures "$APP"
signed Notifications com.osmates.OSMates.Mobile.Notifications "$cloud"
signed Complications com.osmates.OSMates.Mobile.Watch.Complications '{"com.apple.security.application-groups": []}'
refuses "Complications.appex is signed with the wrong com.apple.security.application-groups" \
    check_mobile_signatures "$APP"

# The export names a profile for each program in the archive, and nothing else changes in the options.
takes mobile_export_options "$WORK/ExportOptions.plist" "$APP"
[[ "$(plutil -extract provisioningProfiles json -o - "$WORK/ExportOptions.plist" | jq -cS .)" == "$(jq -cnS \
    '["com.osmates.OSMates.Mobile", "com.osmates.OSMates.Mobile.Notifications", "com.osmates.OSMates.Mobile.Watch",
    "com.osmates.OSMates.Mobile.Watch.Complications", "com.osmates.OSMates.Mobile.Widgets"] | map({(.): "OSMates App Store \(.)"}) | add')" ]] ||
    fail "the export's profiles are $(plutil -p "$WORK/ExportOptions.plist")"
plutil -remove provisioningProfiles "$WORK/ExportOptions.plist"
[[ "$(plutil -convert json -o - "$WORK/ExportOptions.plist" | jq -cS .)" == \
    "$(plutil -convert json -o - "$ROOT/Configs/MobileExportOptions.plist" | jq -cS .)" ]] ||
    fail "the export's options are not Configs/MobileExportOptions.plist's"

# Every program of the app takes its profile and its entitlements from the archive's settings alone, and the workflow
# installs a profile for each.
programs="$(plutil -convert json -o - "$ROOT/OSMates.xcodeproj/project.pbxproj" | jq -r '.objects[] | .buildSettings?
    | select(.PRODUCT_BUNDLE_IDENTIFIER? // "" | test("^com\\.osmates\\.OSMates\\.Mobile(\\.|$)"))
    | [.PRODUCT_BUNDLE_IDENTIFIER, .PROVISIONING_PROFILE_SPECIFIER, .CODE_SIGN_ENTITLEMENTS, .OSMATES_ENTITLEMENTS_YES]
    | map(. // "-") | join(" ")' | sort | uniq -c)"
while read -r configurations id profile entitlements file; do
    [[ "$configurations $profile" == '2 $(OSMATES_MOBILE_PROFILE)' ]] ||
        fail "$id doesn't take its profile from OSMATES_MOBILE_PROFILE in both configurations"
    [[ "$entitlements" == '$(OSMATES_ENTITLEMENTS_$(OSMATES_MOBILE_ICLOUD))' ]] ||
        fail "$id is signed with $entitlements, which a build without a profile can't have"
    [[ "$(plutil -extract 'com\.apple\.security\.application-groups' json -o - "$ROOT/$file")" == \
        '["$(OSMATES_APP_GROUP)"]' ]] || fail "$file doesn't have the app group"
done <<<"$programs"
secret() {
    local name="${1#com.osmates.OSMates.Mobile}"
    [[ -n "$name" ]] || name=.App
    tr '[:lower:].' '[:upper:]_' <<<"MOBILE_PROFILE$name"
}
wanted="$(awk '{ print $2 }' <<<"$programs" | while read -r id; do secret "$id"; done | sort)"
for step in "Check the environment's secrets" "Install the provisioning profiles"; do
    names="$(awk -v step="- name: $step" 'index($0, step) { inside = 1; next } /- (name|uses):/ { inside = 0 } inside' \
        "$ROOT/.github/workflows/mobile-release.yml" | sed -n 's/^ *\(MOBILE_PROFILE_[A-Z_]*\): .*/\1/p' | sort)"
    [[ "$names" == "$wanted" ]] || fail "\"$step\" has the profiles $(tr '\n' ' ' <<<"$names")"
done

# The archive turns iCloud on, and only a signed one names certificates and profiles. No other build has the container.
takes mobile_archive
for argument in OSMATES_MOBILE_ICLOUD=YES CURRENT_PROJECT_VERSION=7 -onlyUsePackageVersionsFromResolvedFile \
    "$ROOT/Configs/MobileRelease.xcconfig"; do
    grep -qxF -- "$argument" "$WORK/xcodebuild" || fail "the archive's xcodebuild has no $argument"
done
rm "$WORK/xcodebuild"
dry_archive() {
    DRY_RUN=1
    mobile_archive
}
takes dry_archive
grep -qx CODE_SIGNING_ALLOWED=NO "$WORK/xcodebuild" || fail "a dry run signs"
grep -qxF "$ROOT/Configs/MobileDevice.xcconfig" "$WORK/xcodebuild" || fail "a dry run names a certificate"
# xcodebuild gives a package's targets no team of their own, and signed by hand each needs one.
for line in 'DEVELOPMENT_TEAM = D7HJ5TFYCU' 'CODE_SIGN_IDENTITY = Apple Distribution' \
    'OSMATES_MOBILE_PROFILE = OSMates App Store $(PRODUCT_BUNDLE_IDENTIFIER)'; do
    grep -qxF "$line" "$ROOT/Configs/MobileRelease.xcconfig" || fail "MobileRelease.xcconfig has no $line"
done
grep -qx 'OSMATES_MOBILE_ICLOUD = NO' "$ROOT/Configs/Shared.xcconfig" || fail "Shared.xcconfig turns iCloud on"
grep -qx 'OSMATES_MOBILE_PROFILE =' "$ROOT/Configs/Shared.xcconfig" || fail "Shared.xcconfig names an App Store profile"

# Validating and uploading need the export and the key, and each asks altool for that alone.
refuses "OSMates.ipa is missing" app_store --validate-app
mkdir -p "$WORK/out/export"
touch "$WORK/out/export/OSMates.ipa"
refuses "set APP_STORE_API_KEY_PATH" app_store --upload-package
export APP_STORE_API_KEY_PATH="$WORK/key.p8" APP_STORE_API_KEY_ID=KEY APP_STORE_API_ISSUER_ID=ISSUER
for command in "validate --validate-app" "upload --upload-package"; do
    rm -f "$WORK/xcrun"
    takes mobile "${command% *}"
    [[ "$(tr '\n' ' ' <"$WORK/xcrun")" == "altool ${command#* } $WORK/out/export/OSMates.ipa --api-key KEY --api-issuer \
ISSUER --p8-file-path $WORK/key.p8 " ]] || fail "${command% *} runs $(tr '\n' ' ' <"$WORK/xcrun")"
done
for build in "" 0 1.2 beta; do
    refuses "the build number is '$build'" build_mobile "$build"
done
for arguments in "" build "validate now" "upload --dry-run"; do
    # shellcheck disable=SC2086
    refuses usage: mobile $arguments
done

# The schema's check reads a deployed one in any order, and names what is missing.
mkdir -p "$WORK/bin"
cat >"$WORK/bin/xcrun" <<'EOF'
#!/bin/sh
echo "$*" >>"$FAKE_CKTOOL/calls"
[ "$2" != export-schema ] || cat "$FAKE_CKTOOL/production.ckdb"
EOF
chmod +x "$WORK/bin/xcrun"
cat >"$WORK/production.ckdb" <<'EOF'
DEFINE SCHEMA

    RECORD TYPE Answer (
        "___createTime" TIMESTAMP,
        sealed          ENCRYPTED BYTES,
        GRANT WRITE TO "_creator"
    );

    RECORD TYPE Closing (
        "___recordID" REFERENCE QUERYABLE,
        sealed        ENCRYPTED BYTES
    );

    RECORD TYPE Question (
        sealed        ENCRYPTED BYTES,
        "___recordID" REFERENCE QUERYABLE
    );
EOF
schema() {
    PATH="$WORK/bin:$PATH" FAKE_CKTOOL="$WORK" "$ROOT/scripts/release/cloudkit.sh" "$@" 2>&1
}
! schema check >/dev/null || fail "the schema's check runs without a token"
export CLOUDKIT_MANAGEMENT_TOKEN=token
output="$(schema check)" || fail "a deployed schema is refused: $output"
sed -i '' '/RECORD TYPE Question/,$s/ QUERYABLE//' "$WORK/production.ckdb"
output="$(schema check)" && fail "a schema without an index is taken"
[[ "$(tail -1 <<<"$output")" == "Question.___recordID REFERENCE QUERYABLE" ]] || fail "the check says $output"
rm "$WORK/calls"
schema develop >/dev/null || fail "the schema isn't imported"
! grep -qi production "$WORK/calls" || fail "develop touches Production: $(cat "$WORK/calls")"
# The record types osmatesd and the app write are the schema's.
kinds="$(sed -n 's/^ *RECORD TYPE \([A-Za-z]*\) .*/\1/p' "$ROOT/Configs/OSMates.ckdb" | sort | tr '\n' ' ')"
[[ "$kinds" == "Answer Closing Question " ]] || fail "the schema's record types are $kinds"

if [[ "$failures" -gt 0 ]]; then
    echo "$failures checks of the iPhone and iPad app's release failed."
    exit 1
fi
echo "mobile.sh's archive, export, signatures and App Store calls, and the CloudKit schema's check: all cases passed."
