#!/usr/bin/env bash
set -euo pipefail

# Nothing is built, signed or uploaded (ADR-0154).

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPTS/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export PATH="$SCRIPTS/fakes:$PATH"
unset OSMATES_FEED_URL OSMATES_DOWNLOADS R2_ACCOUNT_ID R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_BUCKET
GATED_FEED=https://osmates.com/beta/appcast.xml
GATED_FILES=https://osmates.com/beta/files/
failures=0

fail() {
    echo "FAIL: $*"
    failures=$((failures + 1))
}

# step <feed> <downloads> <channel> <step...>: one of release.sh's steps, sourced with those values.
step() {
    local feed="$1" downloads="$2" channel="$3"
    shift 3
    (
        export OSMATES_FEED_URL="$feed" OSMATES_DOWNLOADS="$downloads"
        # shellcheck source=release.sh
        source "$SCRIPTS/../release/release.sh"
        CHANNEL="$channel"
        R2_ENV=(R2_BUCKET=unused)
        "$@"
    )
}

# takes|refuses <part of the error or nothing> <feed> <downloads> <channel> <step...>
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

make_value() {
    sed -n "s/^$1 *?= *//p" "$ROOT/Makefile"
}

# make release's values: the gated feed and files, for a beta only.
[[ "$(make_value OSMATES_FEED_URL)" == "$GATED_FEED" ]] || fail "make release sets $(make_value OSMATES_FEED_URL)"
[[ "$(make_value OSMATES_DOWNLOADS)" == "$GATED_FILES" ]] || fail "make release sets $(make_value OSMATES_DOWNLOADS)"
takes "$GATED_FEED" "$GATED_FILES" beta check_addresses
refuses "release with CHANNEL=beta" "$GATED_FEED" "$GATED_FILES" "" check_addresses
refuses "release with CHANNEL=beta" https://downloads.osmates.com/appcast.xml "$GATED_FILES" "" check_addresses
takes https://downloads.osmates.com/appcast.xml https://downloads.osmates.com/ "" check_addresses
takes https://downloads.osmates.com/appcast.xml https://downloads.osmates.com/ beta check_addresses
refuses "set OSMATES_FEED_URL to https://downloads.osmates.com/appcast.xml" https://osmates.com/appcast.xml \
    https://downloads.osmates.com/ "" check_addresses
takes https://osmates.com/appcast.xml https://downloads.osmates.com/ beta check_addresses
refuses "set OSMATES_FEED_URL" "" "$GATED_FILES" beta check_addresses
refuses "set OSMATES_FEED_URL" http://osmates.com/beta/appcast.xml "$GATED_FILES" beta check_addresses
refuses "set OSMATES_FEED_URL" "https://osmates.com/beta/appcast.xml?token=x" "$GATED_FILES" beta check_addresses
refuses "set OSMATES_DOWNLOADS" "$GATED_FEED" "" beta check_addresses
refuses "set OSMATES_DOWNLOADS" "$GATED_FEED" https://osmates.com/beta/files beta check_addresses
refuses "set OSMATES_DOWNLOADS" "$GATED_FEED" file:///tmp/files/ beta check_addresses
refuses "set OSMATES_DOWNLOADS" "$GATED_FEED" "https://osmates.com/beta/files/?x=/" beta check_addresses

# The build's feed is the setting a release passes, empty otherwise, so no other build has a feed to read.
[[ "$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$ROOT/OSMates/Info.plist")" == '$(OSMATES_FEED_URL)' ]] ||
    fail "Info.plist's SUFeedURL is not \$(OSMATES_FEED_URL)"
[[ "$(sed -n 's/^OSMATES_FEED_URL *= *//p' "$ROOT/Configs/Shared.xcconfig")" == "" ]] ||
    fail "Shared.xcconfig gives OSMATES_FEED_URL a value"
grep -q "OSMATES_FEED_URL=\"\$FEED_URL\"" "$SCRIPTS/../release/release.sh" || fail "release.sh does not build with its feed"

# check_sparkle reads the app's SUFeedURL against OSMATES_FEED_URL.
app="$WORK/OSMates.app"
mkdir -p "$app/Contents"
key="$(sed -n 's/^SPARKLE_PUBLIC_ED_KEY=//p' "$SCRIPTS/../release/release.sh")"
for setting in "SUPublicEDKey string $key" "SUFeedURL string $GATED_FEED" "SUVerifyUpdateBeforeExtraction bool true" \
    "SURequireSignedFeed bool true"; do
    read -r name type value <<<"$setting"
    /usr/libexec/PlistBuddy -c "Add :$name $type $value" "$app/Contents/Info.plist" >/dev/null
done
takes "$GATED_FEED" "$GATED_FILES" beta check_sparkle "$app"
refuses "SUFeedURL is '$GATED_FEED', not 'https://downloads.osmates.com/appcast.xml'" \
    https://downloads.osmates.com/appcast.xml https://downloads.osmates.com/ "" check_sparkle "$app"

# check_app_intents reads the metadata Xcode writes into the app (ADR-0180).
intents="$WORK/Intents.app/Contents/Resources/Metadata.appintents/extract.actionsdata"
mkdir -p "$(dirname "$intents")"
cat > "$intents" << 'JSON'
{"actions": {"StartMachineIntent": {}, "ShutDownMachineIntent": {}, "ForceStopMachineIntent": {},
 "SuspendMachineIntent": {}, "TakeSnapshotIntent": {}}, "entities": {"MachineEntity": {}},
 "autoShortcuts": [{"actionIdentifier": "StartMachineIntent"}, {"actionIdentifier": "ShutDownMachineIntent"},
 {"actionIdentifier": "SuspendMachineIntent"}, {"actionIdentifier": "TakeSnapshotIntent"}]}
JSON
takes "" "" "" check_app_intents "$WORK/Intents.app"
jq '.autoShortcuts[2].actionIdentifier = "ShutDownMachineIntent"' "$intents" > "$WORK/repeated.json"
cp "$intents" "$WORK/whole.json"
mv "$WORK/repeated.json" "$intents"
refuses "not four on four intent types" "" "" "" check_app_intents "$WORK/Intents.app"
jq 'del(.actions.SuspendMachineIntent)' "$WORK/whole.json" > "$intents"
refuses "lacks SuspendMachineIntent" "" "" "" check_app_intents "$WORK/Intents.app"
rm "$intents"
refuses "has no App Intents metadata" "" "" "" check_app_intents "$WORK/Intents.app"

# Xcode signs each program with its target's entitlements file, which carries Enhanced Security's as the release checks
# them (ADR-0181).
committed_of() {
    entitlements_of() { plutil -convert json -o - "$1"; }
    architectures_of() { echo arm64; }
    check_hardened_process "$ROOT/$1"
}
for file in OSMates/OSMates.entitlements OSMatesDaemon/OSMatesDaemon.entitlements OSMatesCLI/OSMatesCLI.entitlements \
    OSMatesRemoteHelper/OSMatesRemoteHelper.entitlements OSMatesWorker/OSMatesWorker.entitlements; do
    takes "" "" "" committed_of "$file"
    [[ "$(grep -c "CODE_SIGN_ENTITLEMENTS = $file;" "$ROOT/OSMates.xcodeproj/project.pbxproj")" == 2 ]] ||
        fail "the project does not sign its Debug and Release builds with $file"
done

# check_enhanced_security reads each program's slices and their entitlements, here from $WORK/secure: <role>.archs and
# <role>.json, which a program without entitlements lacks. The roles keep apart names that differ in case alone.
security_value() {
    printf '%s' "$ENHANCED_SECURITY"
}
security_of() {
    role() {
        case "$1" in
        */MacOS/OSMates) echo app ;;
        */osmatesd) echo daemon ;;
        */osmates) echo cli ;;
        */osmates-remoted) echo remote ;;
        */OSMatesWorker) echo worker ;;
        esac
    }
    entitlements_of() { cat "$WORK/secure/$(role "$1").json" 2>/dev/null; }
    architectures_of() { cat "$WORK/secure/$(role "$1").archs"; }
    check_enhanced_security "$WORK/Secure.app"
}
secured() {
    local extra="${2:-}"
    [[ -n "$extra" ]] || extra='{}'
    jq --argjson want "$(step "" "" "" security_value)" '$want + .' <<<"$extra" >"$WORK/secure/$1.json"
}
mkdir -p "$WORK/secure"
for role in app daemon cli remote worker; do
    secured "$role"
    echo "arm64 arm64e" >"$WORK/secure/$role.archs"
done
secured worker '{"com.apple.security.hypervisor": true}'
echo arm64 >"$WORK/secure/app.archs"
echo arm64 >"$WORK/secure/worker.archs"
takes "" "" "" security_of
echo arm64 >"$WORK/secure/cli.archs"
refuses "osmates has no arm64e slice" "" "" "" security_of
echo "arm64 arm64e" >"$WORK/secure/cli.archs"
secured daemon
jq 'del(.["com.apple.security.hardened-process.checked-allocations.soft-mode"])' "$WORK/secure/daemon.json" \
    >"$WORK/secure/daemon.edited"
mv "$WORK/secure/daemon.edited" "$WORK/secure/daemon.json"
refuses "does not have Enhanced Security's com.apple.security.hardened-process.checked-allocations.soft-mode" \
    "" "" "" security_of
secured daemon
secured worker '{"com.apple.security.hardened-process.no-guard-objects": true}'
refuses "does not have Enhanced Security's com.apple.security.hardened-process.no-guard-objects" "" "" "" security_of
secured worker
secured remote '{"com.apple.security.hardened-process.enhanced-security-version-string": 2}'
refuses "enhanced-security-version-string" "" "" "" security_of
secured remote
rm "$WORK/secure/app.json"
refuses "MacOS/OSMates's arm64 slice has no entitlements" "" "" "" security_of
secured app
rm "$WORK/secure/remote.archs"
refuses "osmates-remoted is not a program lipo reads" "" "" "" security_of

# Only the worker's configurations name a profile, by a setting that only a release's archive and export give it
# (ADR-0191).
worker_profile="$(sed -n 's/^WORKER_PROFILE="\(.*\)"$/\1/p' "$SCRIPTS/../release/release.sh")"
[[ "$worker_profile" == "OSMates Worker Developer ID" ]] || fail "release.sh names the worker's profile $worker_profile"
[[ "$(awk '/buildSettings = \{/ { block = "" } { block = block $0 "\n" } /name = (Debug|Release);/ {
    if (block ~ /PROVISIONING_PROFILE_SPECIFIER/) {
        print (block ~ /PRODUCT_BUNDLE_IDENTIFIER = com\.osmates\.OSMates\.Worker;/ &&
            block ~ /PROVISIONING_PROFILE_SPECIFIER = "\$\(OSMATES_WORKER_PROFILE\)";/) ? "worker" : "other"
    }
}' "$ROOT/OSMates.xcodeproj/project.pbxproj" | tr '\n' ' ')" == "worker worker " ]] ||
    fail "the project does not give the worker's two configurations alone \$(OSMATES_WORKER_PROFILE)"
grep -q '^OSMATES_WORKER_PROFILE =$' "$ROOT/Configs/Shared.xcconfig" ||
    fail "Shared.xcconfig does not leave OSMATES_WORKER_PROFILE empty"
grep -q 'OSMATES_WORKER_PROFILE="$WORKER_PROFILE"' "$SCRIPTS/../release/release.sh" ||
    fail "release.sh does not archive with the worker's profile"
[[ "$(plutil -extract provisioningProfiles json -o - "$ROOT/Configs/ExportOptions.plist" | jq -c .)" == \
    "{\"com.osmates.OSMates.Worker\":\"$worker_profile\"}" ]] ||
    fail "ExportOptions.plist does not map the worker alone to $worker_profile"

# Profiles as the developer portal signs them, here with a throwaway key; security cms reads them as it reads the
# portal's.
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$WORK/signer.key" -out "$WORK/signer.pem" -days 1 \
    -subj "/CN=OSMates tests" 2>/dev/null
openssl x509 -in "$WORK/signer.pem" -outform DER -out "$WORK/signer.cer"
SIGNER_SHA1="$(shasum -a 1 "$WORK/signer.cer" | cut -d ' ' -f 1 | tr '[:lower:]' '[:upper:]')"
mkdir -p "$WORK/profiles"
# profile <name> <uuid> [one plutil edit]
profile() {
    local name="$1" uuid="$2" plist="$WORK/profile.plist"
    shift 2
    cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>DeveloperCertificates</key>
    <array><data>$(base64 -i "$WORK/signer.cer")</data></array>
    <key>Entitlements</key>
    <dict>
        <key>com.apple.application-identifier</key>
        <string>D7HJ5TFYCU.com.osmates.OSMates.Worker</string>
        <key>com.apple.developer.accessory-access.usb</key>
        <true/>
        <key>com.apple.developer.team-identifier</key>
        <string>D7HJ5TFYCU</string>
    </dict>
    <key>ExpirationDate</key>
    <date>2099-01-01T00:00:00Z</date>
    <key>Name</key>
    <string>$name</string>
    <key>ProvisionsAllDevices</key>
    <true/>
    <key>TeamIdentifier</key>
    <array><string>D7HJ5TFYCU</string></array>
    <key>UUID</key>
    <string>$uuid</string>
</dict>
</plist>
EOF
    if [[ $# -gt 0 ]]; then
        plutil "$@" "$plist"
    fi
    openssl smime -sign -binary -nodetach -outform DER -in "$plist" -signer "$WORK/signer.pem" \
        -inkey "$WORK/signer.key" -out "$WORK/profiles/$uuid.provisionprofile"
}

# The preflight against $WORK/profiles, with the keychain's Developer ID Application identity that signed the fixtures.
profile_preflight() {
    PROFILES="$WORK/profiles"
    APPLICATION="Developer ID Application: OSMates Tests (D7HJ5TFYCU)"
    identity_hashes() {
        if [[ "$1" == "$APPLICATION" ]]; then
            echo "$SIGNER_SHA1"
        fi
    }
    local missing
    missing="$(missing_worker_profile)"
    [[ -z "$missing" ]] || die "$missing"
}
WORKER_UUID=11111111-1111-4111-8111-111111111111
WORKER_ID=com.osmates.OSMates.Worker
refuses "no profile in $WORK/profiles is named OSMates Worker Developer ID" "" "" "" profile_preflight
refuses "Profiles page, make a Developer ID profile named OSMates Worker Developer ID for the App ID $WORKER_ID" \
    "" "" "" profile_preflight
profile "Mac Team Provisioning Profile: com.osmates.OSMates.Worker" 22222222-2222-4222-8222-222222222222 \
    -remove ProvisionsAllDevices
echo "not a profile" >"$WORK/profiles/33333333-3333-4333-8333-333333333333.provisionprofile"
refuses "no profile in $WORK/profiles is named" "" "" "" profile_preflight
profile "$worker_profile" "$WORKER_UUID"
takes "" "" "" profile_preflight
profile "$worker_profile" 44444444-4444-4444-8444-444444444444
refuses "2 profiles in $WORK/profiles are named OSMates Worker Developer ID; keep only the current one" "" "" "" \
    profile_preflight
rm "$WORK/profiles/44444444-4444-4444-8444-444444444444.provisionprofile"
expect_profile() {
    local reason="$1"
    shift
    profile "$worker_profile" "$WORKER_UUID" "$@"
    refuses "$WORKER_UUID.provisionprofile $reason" "" "" "" profile_preflight
}
expect_profile "is not a Developer ID profile" -remove ProvisionsAllDevices
# entitlements <App ID> [the USB entitlement's value]
entitlements() {
    jq -cn --arg id "$1" --argjson usb "${2:-null}" '{"com.apple.application-identifier": $id}
        + if $usb == null then {} else {"com.apple.developer.accessory-access.usb": $usb} end'
}
expect_profile "is not team D7HJ5TFYCU's" -replace TeamIdentifier -json '["ABCDE12345"]'
expect_profile "is not for the App ID $WORKER_ID" -replace Entitlements -json \
    "$(entitlements D7HJ5TFYCU.com.osmates.OSMates true)"
expect_profile "is not for the App ID $WORKER_ID" -replace Entitlements -json "$(entitlements 'D7HJ5TFYCU.*' true)"
expect_profile "expired on 2020-01-01T00:00:00Z" -replace ExpirationDate -date 2020-01-01T00:00:00Z
expect_profile "lacks com.apple.developer.accessory-access.usb" -replace Entitlements -json \
    "$(entitlements "D7HJ5TFYCU.$WORKER_ID")"
expect_profile "lacks com.apple.developer.accessory-access.usb" -replace Entitlements -json \
    "$(entitlements "D7HJ5TFYCU.$WORKER_ID" false)"
expect_profile "lacks the certificate of Developer ID Application: OSMates Tests (D7HJ5TFYCU)" \
    -replace DeveloperCertificates -xml "<array><data>$(printf 'another certificate' | base64)</data></array>"
profile "$worker_profile" "$WORKER_UUID" -replace DeveloperCertificates -xml \
    "<array><data>$(printf 'another certificate' | base64)</data><data>$(base64 -i "$WORK/signer.cer")</data></array>"
takes "" "" "" profile_preflight
profile "$worker_profile" "$WORKER_UUID"

# check_worker_profile reads the exported worker's embedded profile against the installed one, and each slice's
# entitlements from $WORK/worker.json.
exported_worker() {
    PROFILES="$WORK/profiles"
    entitlements_of() { cat "$WORK/worker.json"; }
    architectures_of() { echo arm64; }
    check_worker_profile "$WORK/Signed.app"
}
signed_worker="$WORK/Signed.app/Contents/Helpers/OSMatesWorker.app/Contents"
mkdir -p "$signed_worker/MacOS"
echo '{"com.apple.developer.accessory-access.usb": true, "com.apple.security.hypervisor": true}' >"$WORK/worker.json"
refuses "the worker has no embedded.provisionprofile" "" "" "" exported_worker
cp "$WORK/profiles/$WORKER_UUID.provisionprofile" "$signed_worker/embedded.provisionprofile"
takes "" "" "" exported_worker
echo '{"com.apple.security.hypervisor": true}' >"$WORK/worker.json"
refuses "the worker's arm64 slice does not claim com.apple.developer.accessory-access.usb" "" "" "" exported_worker
echo '{"com.apple.developer.accessory-access.usb": true}' >"$WORK/worker.json"
cp "$WORK/profiles/22222222-2222-4222-8222-222222222222.provisionprofile" "$signed_worker/embedded.provisionprofile"
refuses "the worker's embedded.provisionprofile is not the installed OSMates Worker Developer ID" "" "" "" \
    exported_worker
cp "$WORK/profiles/$WORKER_UUID.provisionprofile" "$signed_worker/embedded.provisionprofile"
cp "$WORK/profiles/$WORKER_UUID.provisionprofile" "$WORK/Signed.app/Contents/embedded.provisionprofile"
refuses "Signed.app/Contents/embedded.provisionprofile is a provisioning profile outside the worker's" "" "" "" \
    exported_worker
rm "$WORK/Signed.app/Contents/embedded.provisionprofile"
takes "" "" "" exported_worker

# The release's date is the release commit's in UTC, which the build carries; no other build has one (ADR-0164).
[[ "$(/usr/libexec/PlistBuddy -c 'Print :OSMatesReleaseDate' "$ROOT/OSMates/Info.plist")" == '$(OSMATES_RELEASE_DATE)' ]] ||
    fail "Info.plist's OSMatesReleaseDate is not \$(OSMATES_RELEASE_DATE)"
[[ "$(sed -n 's/^OSMATES_RELEASE_DATE *= *//p' "$ROOT/Configs/Shared.xcconfig")" == "" ]] ||
    fail "Shared.xcconfig gives OSMATES_RELEASE_DATE a value"
grep -q 'OSMATES_RELEASE_DATE="$RELEASE_DATE"' "$SCRIPTS/../release/release.sh" ||
    fail "release.sh does not build with its date"

repo() {
    git -c user.name=OSMates -c user.email=tests@osmates.invalid -c commit.gpgsign=false -C "$@"
}

EDITION="$WORK/edition"
PRIVATE="$WORK/private"
mkdir -p "$EDITION" "$PRIVATE"
repo "$EDITION" init -q
repo "$PRIVATE" init -q
GIT_COMMITTER_DATE="2026-11-10T08:30:00+07:00" repo "$EDITION" commit -q --allow-empty -m first
dated() {
    ROOT="$EDITION"
    [[ "$(release_date)" == 2026-11-10T01:30:00Z ]] || die "release_date says $(release_date)"
}
takes "" "" "" dated

# check_edition <version> in a checkout at $EDITION: the official app, every release but a beta before 1.0.0 without the
# private package, needs the private package at the commit HEAD records.
edition_in() {
    VERSION="$1"
    ROOT="$EDITION"
    PRIVATE_EDITION="$EDITION/Packages/OSMatesEdition/Pro"
    check_edition
}
takes "$GATED_FEED" "$GATED_FILES" beta edition_in 0.4.0
refuses "needs the private package in Packages/OSMatesEdition/Pro" "" "" "" edition_in 1.0.0
refuses "needs the private package in Packages/OSMatesEdition/Pro" "" "" "" edition_in 0.4.0
refuses "OSMates 1.2.0 beta is the official app, which needs the private package" "$GATED_FEED" "$GATED_FILES" beta \
    edition_in 1.2.0
echo '// swift-tools-version: 6.2' >"$PRIVATE/Package.swift"
repo "$PRIVATE" add Package.swift
repo "$PRIVATE" commit -q -m private
recorded="$(repo "$PRIVATE" rev-parse HEAD)"
git clone -q "$PRIVATE" "$EDITION/Packages/OSMatesEdition/Pro"
refuses "is not a submodule HEAD records" "" "" "" edition_in 1.0.0
refuses "is not a submodule HEAD records" "$GATED_FEED" "$GATED_FILES" beta edition_in 1.2.0
refuses "is not a submodule HEAD records" "$GATED_FEED" "$GATED_FILES" beta edition_in 0.4.0
repo "$EDITION" update-index --add --cacheinfo "160000,$recorded,Packages/OSMatesEdition/Pro"
repo "$EDITION" commit -q -m "record the private package"
takes "" "" "" edition_in 1.0.0
takes "$GATED_FEED" "$GATED_FILES" beta edition_in 1.2.0
takes "$GATED_FEED" "$GATED_FILES" beta edition_in 0.4.0
echo "// changed" >>"$EDITION/Packages/OSMatesEdition/Pro/Package.swift"
refuses "Packages/OSMatesEdition/Pro has changes" "" "" "" edition_in 1.0.0
refuses "Packages/OSMatesEdition/Pro has changes" "$GATED_FEED" "$GATED_FILES" beta edition_in 1.2.0
refuses "Packages/OSMatesEdition/Pro has changes" "$GATED_FEED" "$GATED_FILES" beta edition_in 0.4.0
repo "$EDITION/Packages/OSMatesEdition/Pro" commit -q -am other
refuses "which HEAD records" "" "" "" edition_in 1.0.0
refuses "which HEAD records" "$GATED_FEED" "$GATED_FILES" beta edition_in 0.4.0

# check_aggregate_sources <version> <private package>: the official app, and a beta before 1.0.0 with the private
# package, hand on viofs' source with WinFsp under GPLv3; a beta before 1.0.0 from source needs none.
sources_in() {
    VERSION="$1"
    ROOT="$EDITION"
    PRIVATE_EDITION="$2"
    check_aggregate_sources
}
official="$EDITION/Packages/OSMatesEdition/Pro"
from_source="$WORK/no-private-package"
mkdir -p "$EDITION/ThirdParty/virtio-win"
echo '{"name": "virtio-win"}' >"$EDITION/ThirdParty/virtio-win/component.json"
refuses "names no sourceArchive for viofs" "" "" "" sources_in 1.0.0 "$official"
refuses "names no sourceArchive for viofs" "" "" "" sources_in 1.0.0 "$from_source"
refuses "names no sourceArchive for viofs" "$GATED_FEED" "$GATED_FILES" beta sources_in 1.2.0 "$from_source"
refuses "names no sourceArchive for viofs" "$GATED_FEED" "$GATED_FILES" beta sources_in 0.4.0 "$official"
takes "$GATED_FEED" "$GATED_FILES" beta sources_in 0.4.0 "$from_source"
echo '{"sourceArchive": {"commit": "0123456789abcdef0123456789abcdef01234567"}}' \
    >"$EDITION/ThirdParty/virtio-win/component.json"
takes "" "" "" sources_in 1.0.0 "$official"
takes "$GATED_FEED" "$GATED_FILES" beta sources_in 1.2.0 "$official"
takes "$GATED_FEED" "$GATED_FILES" beta sources_in 0.4.0 "$official"

# check_edition_reach <version> <private package>: only osmatesd carries the private module; Release never reads TestEdition or TestAccount.
reach_of() {
    VERSION="$1"
    PRIVATE_EDITION="$2"
    check_edition_reach "$reach"
}
reach="$WORK/Reach.app"
spdx="$reach/Contents/Resources/Acknowledgments/OSMates.spdx.json"
mkdir -p "$reach/Contents/MacOS" "$reach/Contents/Helpers/OSMatesWorker.app/Contents/MacOS" "$(dirname "$spdx")"
for file in MacOS/OSMates Helpers/osmates Helpers/osmates-remoted Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker; do
    echo program >"$reach/Contents/$file"
done
echo osmatesd >"$reach/Contents/Helpers/osmatesd"
echo '{"licenseDeclared": "MIT"}' >"$spdx"
refuses "osmatesd does not carry OSMatesPro" "" "" "" reach_of 1.0.0 "$from_source"
refuses "osmatesd does not carry OSMatesPro" "$GATED_FEED" "$GATED_FILES" beta reach_of 1.2.0 "$from_source"
refuses "osmatesd does not carry OSMatesPro" "$GATED_FEED" "$GATED_FILES" beta reach_of 0.4.0 "$official"
takes "$GATED_FEED" "$GATED_FILES" beta reach_of 0.4.0 "$from_source"
echo '{"licenseDeclared": "MIT AND LicenseRef-OSMates-License-Agreement"}' >"$spdx"
refuses "declares the license agreement, but osmatesd does not carry" "$GATED_FEED" "$GATED_FILES" beta \
    reach_of 0.4.0 "$from_source"
echo '$s10OSMatesPro0B7EditionV' >"$reach/Contents/Helpers/osmatesd"
takes "" "" "" reach_of 1.0.0 "$official"
takes "$GATED_FEED" "$GATED_FILES" beta reach_of 1.2.0 "$official"
takes "$GATED_FEED" "$GATED_FILES" beta reach_of 0.4.0 "$official"
echo '{"licenseDeclared": "MIT"}' >"$spdx"
refuses "does not declare the license agreement" "" "" "" reach_of 1.0.0 "$official"
refuses "does not declare the license agreement" "$GATED_FEED" "$GATED_FILES" beta reach_of 0.4.0 "$official"
echo '{"licenseDeclared": "MIT AND LicenseRef-OSMates-License-Agreement"}' >"$spdx"
echo '$s10OSMatesPro0B7EditionV' >"$reach/Contents/Helpers/osmates"
refuses "osmates carries OSMatesPro" "" "" "" reach_of 1.0.0 "$official"
echo program >"$reach/Contents/Helpers/osmates"
echo TestEdition >>"$reach/Contents/Helpers/osmatesd"
refuses "reads the TestEdition default" "" "" "" reach_of 1.0.0 "$official"
echo '$s10OSMatesPro0B7EditionV' >"$reach/Contents/Helpers/osmatesd"
echo '$s13OSMatesDaemon11TestAccountV' >>"$reach/Contents/Helpers/osmatesd"
refuses "reads the TestAccount default" "" "" "" reach_of 1.0.0 "$official"
refuses "reads the TestAccount default" "$GATED_FEED" "$GATED_FILES" beta reach_of 1.2.0 "$official"
echo osmatesd >"$reach/Contents/Helpers/osmatesd"
echo TestAccount >>"$reach/Contents/Helpers/osmatesd"
echo '{"licenseDeclared": "MIT"}' >"$spdx"
refuses "reads the TestAccount default" "$GATED_FEED" "$GATED_FILES" beta reach_of 0.4.0 "$from_source"
echo osmatesd >"$reach/Contents/Helpers/osmatesd"
takes "$GATED_FEED" "$GATED_FILES" beta reach_of 0.4.0 "$from_source"

# The notes link the SBOM, the source archive and the release before under OSMATES_DOWNLOADS.
notes_in() {
    ROOT="$WORK/root"
    OUT="$WORK/out"
    VERSION=0.3.0
    notes
}
mkdir -p "$WORK/root/docs/releases" "$WORK/root/docs/guide" "$WORK/out/feed" "$WORK/out/beside"
printf '## Added\n\n- Beta updates.\n' >"$WORK/root/docs/releases/0.3.0.md"
printf '# Known issues\n\n## Windows\n\nSee [the agent](windows-guest-agent.md).\n' \
    >"$WORK/root/docs/guide/known-issues.md"
touch "$WORK/out/beside/winfsp-2.1-source.tar.gz"
cat >"$WORK/out/feed/appcast.xml" <<'EOF'
<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
    <channel>
        <item><title>0.2.0</title><sparkle:version>0.2.0</sparkle:version></item>
    </channel>
</rss>
EOF
takes "$GATED_FEED" "$GATED_FILES" beta notes_in
for link in "(${GATED_FILES}OSMates-0.3.0.spdx.json)" "(${GATED_FILES}winfsp-2.1-source.tar.gz)" \
    "(${GATED_FILES}OSMates-0.2.0.dmg)"; do
    grep -qF "$link" "$WORK/out/feed/OSMates-0.3.0.md" || fail "the notes do not link $link"
done
if grep -q downloads.osmates.com "$WORK/out/feed/OSMates-0.3.0.md"; then
    fail "the notes still link downloads.osmates.com"
fi

# publish.sh <folder> against the fake bucket.
BUCKET="$WORK/bucket"
FEED="$WORK/feed"
mkdir -p "$BUCKET" "$FEED"
export FAKE_R2_FOLDER="$BUCKET"
publish() {
    env R2_ACCOUNT_ID=account R2_ACCESS_KEY_ID=key R2_SECRET_ACCESS_KEY=secret R2_BUCKET=osmates-downloads R2_FOLDER=beta/ \
        OSMATES_DOWNLOADS="$GATED_FILES" "$@" "$SCRIPTS/../release/publish.sh" "$FEED" 2>&1
}

publishes() {
    local output
    output="$(publish "$@")" || fail "publish $* was refused: $output"
}

stops() {
    local reason="$1" output
    shift
    if output="$(publish "$@")"; then
        fail "publish $* was taken"
    elif [[ "$output" != *"$reason"* ]]; then
        fail "publish $* was refused for another reason: $output"
    fi
}

feed_naming() {
    cat >"$FEED/appcast.xml" <<EOF
<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
    <channel>
        <item>
            <sparkle:version>0.3.0</sparkle:version>
            <enclosure url="$1" length="4" type="application/octet-stream"/>
        </item>
    </channel>
</rss>
EOF
}

echo dmg >"$FEED/OSMates-0.3.0.dmg"
echo spdx >"$FEED/OSMates-0.3.0.spdx.json"
feed_naming https://downloads.osmates.com/OSMates-0.3.0.dmg
stops "names files outside $GATED_FILES" OSMATES_DOWNLOADS="$GATED_FILES"
stops "set OSMATES_DOWNLOADS" OSMATES_DOWNLOADS=
feed_naming "${GATED_FILES}OSMates-0.3.0.dmg"
stops "set R2_SECRET_ACCESS_KEY" R2_SECRET_ACCESS_KEY=
[[ ! -f "$BUCKET/.calls" ]] || fail "a refused publish called the bucket"
publishes
for name in OSMates-0.3.0.dmg OSMates-0.3.0.spdx.json appcast.xml; do
    cmp -s "$FEED/$name" "$BUCKET/beta/$name" || fail "the bucket does not have beta/$name"
done
[[ ! -e "$BUCKET/OSMates-0.3.0.dmg" ]] || fail "the release went to the bucket's root"
[[ "$(grep put-object "$BUCKET/.calls" | tail -1)" == "put-object osmates-downloads beta/appcast.xml" ]] ||
    fail "the appcast was not uploaded last: $(cat "$BUCKET/.calls")"
: >"$BUCKET/.calls"
publishes
[[ "$(grep -c put-object "$BUCKET/.calls")" == 1 ]] || fail "a second publish uploaded more than the appcast"
echo other >"$BUCKET/beta/OSMates-0.3.0.dmg"
echo 0000 >"$BUCKET/beta/OSMates-0.3.0.dmg.sha256"
stops "osmates-downloads has another OSMates-0.3.0.dmg"
stops "R2_FOLDER is beta: a folder name ending in /" R2_FOLDER=beta

if [[ $failures -gt 0 ]]; then
    exit 1
fi
echo "release.sh's feed and downloads, its edition and date, the worker's profile, the notes' links and publish.sh:" \
    "all cases passed."
