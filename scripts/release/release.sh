#!/usr/bin/env bash
set -euo pipefail

# Usage: release.sh tag <tag>                  on the release Mac: checks what needs no build, then pushes a signed tag
#        release.sh check-tag <tag>            the release job: the pushed tag is one a release is built from
#        release.sh build [--dry-run] <tag>    builds, signs and notarizes the release into .build/release/publish
#        release.sh feed [--dry-run] <tag>     adds it to the appcast, with Sparkle's key alone
#        release.sh dsyms <tag>                encrypts the dSYMs to DSYM_RECIPIENT
# A tag v<version> is a release of the default channel, v<version>-beta.<n> a beta (ADR-0230). A dry run builds the
# tree without the private package or a signature, signs the appcast with a throwaway key, and lists every check a
# release would refuse. OSMATES_BUILD_LOG keeps xcodebuild's output in a file.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# Beside this script, also when a test sources it with another ROOT.
SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APPCAST="$SCRIPTS/appcast.sh"
CASK="$SCRIPTS/cask.sh"
DISK_IMAGE="$SCRIPTS/dmg.sh"
# shellcheck source=scripts/release/github.sh
source "$SCRIPTS/github.sh"
TEAM=D7HJ5TFYCU
NOTARY_PROFILE=osmates-notary
SPARKLE_ACCOUNT=osmates
# The public key of Sparkle's key under the account osmates. Only a release's build carries it, so no other build
# checks for updates.
SPARKLE_PUBLIC_ED_KEY=7aqOmDERrZqATEAhDdw0Y4jaxlfOCNY+agqU/E28h1E=
# macOS launches a worker that claims the USB entitlement only with a profile that authorizes it (ADR-0191).
WORKER_PROFILE="OSMates Worker Developer ID"
WORKER_ID=com.osmates.OSMates.Worker
USB_ENTITLEMENT=com.apple.developer.accessory-access.usb
VIRTUALIZATION_ENTITLEMENT=com.apple.security.virtualization
# osmatesd's keychain access group and CloudKit need a profile, which only a bundle embeds, so osmatesd is an app of its
# own with its own group alone and one container's production environment (ADR-0260 point 21).
DAEMON_PROFILE="OSMates Daemon Developer ID"
DAEMON_ID=com.osmates.OSMates.Daemon
DAEMON_ENTITLEMENTS=OSMatesDaemon/OSMatesDaemonRelease.entitlements
GROUPS_ENTITLEMENT=keychain-access-groups
DAEMON_GROUPS='["D7HJ5TFYCU.com.osmates.OSMates.Daemon"]'
DAEMON_ICLOUD='{
    "com.apple.developer.icloud-container-environment": "Production",
    "com.apple.developer.icloud-container-identifiers": ["iCloud.com.osmates.OSMates"],
    "com.apple.developer.icloud-services": ["CloudKit"]
}'
DAEMON_BUNDLE=Helpers/osmatesd.app
DAEMON_PROGRAM=$DAEMON_BUNDLE/Contents/MacOS/osmatesd
# osmatesd's program before its bundle, which agents that an earlier build registered still name: a program signed as
# osmatesd, as launchd requires of the job, that runs osmatesd's (ADR-0260 point 21).
DAEMON_LAUNCHER=Helpers/osmatesd
# The template osmatesd copies into a launcher for each of a guest's apps, signing the copy ad hoc with the template's
# entitlements (ADR-0249 point 12).
LAUNCHER_TEMPLATE="Helpers/OSMates App.app"
LAUNCHER_PROGRAM="$LAUNCHER_TEMPLATE/Contents/MacOS/OSMates App"
RENDER_SERVER=Helpers/OSMatesWorker.app/Contents/Helpers/RenderServer.app
# macOS launches an app that claims associated domains only with a profile that allows them (ADR-0212).
APP_PROFILE="OSMates Developer ID"
APP_ID=com.osmates.OSMates
APP_ENTITLEMENTS=OSMates/OSMatesOfficial.entitlements
DOMAINS_ENTITLEMENT=com.apple.developer.associated-domains
APP_DOMAINS='["webcredentials:account.tablepro.app","applinks:account.tablepro.app"]'
# The account service's prices, the plans the official app is sold with (ADR-0212 point 19).
PRICING=https://api.osmates.com/v2/pricing
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
# Xcode builds every package for arm64e.x1 too, checked pointer arithmetic, which no program of OSMates takes; the
# archive leaves it out of the packages and so of the shared framework (ADR-0220). It replaces
# Configs/Shared.xcconfig's, so it keeps x86_64 out too (ADR-0221).
EXCLUDED_ARCHS="x86_64 arm64e.x1"
# The tag's release on GitHub; another value is a test's.
DOWNLOADS="${OSMATES_DOWNLOADS:-}"
# Where the app sends the crash reports and usage statistics the person turns on; only a release's build has it
# (ADR-0126).
REPORTS_URL=https://osmates.com/api/reports/v1
# Enhanced Security's runtime protections, which every program Xcode builds into the app carries; memory tagging stays
# in soft mode until a run on a Mac with an M5 shows no tag fault (ADR-0181).
ENHANCED_SECURITY='{
    "com.apple.security.hardened-process": true,
    "com.apple.security.hardened-process.checked-allocations": true,
    "com.apple.security.hardened-process.checked-allocations.soft-mode": true,
    "com.apple.security.hardened-process.dyld-ro": true,
    "com.apple.security.hardened-process.enhanced-security-version-string": "2",
    "com.apple.security.hardened-process.hardened-heap": true,
    "com.apple.security.hardened-process.platform-restrictions-string": "2"
}'
# The six programs, their slices and the rpaths they find the shared framework by, in order. The helpers run arm64e
# alone, with pointer authentication; the app and the worker load Sparkle's and the renderer's libraries, which are
# arm64 alone (ADR-0181, ADR-0220). The launcher template builds arm64 alone and has no rpath: its copies run outside
# the app, so it loads no shared framework (ADR-0249). osmatesd finds it from its bundle as the worker does (ADR-0260
# point 21).
PROGRAMS=(
    "MacOS/OSMates|arm64|@executable_path/../Frameworks"
    "$DAEMON_PROGRAM|arm64e|@executable_path/../../../../Frameworks"
    "Helpers/osmates|arm64e|@executable_path/../Frameworks"
    "Helpers/osmates-remoted|arm64e|@executable_path/../Frameworks"
    "Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker|arm64|@executable_path/../Frameworks @executable_path/../../../../Frameworks"
    "$LAUNCHER_PROGRAM|arm64|"
)
# The framework the app embeds once and every program but the launcher template loads, and its Swift modules, which no
# program may define: a module linked twice would run as two copies (ADR-0220).
CORE_FRAMEWORK=Contents/Frameworks/OSMatesCore.framework
CORE=$CORE_FRAMEWORK/Versions/A/OSMatesCore
CORE_INSTALL_NAME=@rpath/OSMatesCore.framework/Versions/A/OSMatesCore
CORE_SLICES="arm64 arm64e"
CORE_MODULES=(OSMatesDomain OSMatesApplication OSMatesProcess OSMatesPlatform OSMatesContracts OSMatesXPC OSMatesAPI
    OSMatesMCP OSMatesClients OSMatesStorage OSMatesVision OSMatesSSH OSMatesVmnet)
# Sparkle's framework, which only the app loads beside the shared one.
SPARKLE_INSTALL_NAME=@rpath/Sparkle.framework/Versions/B/Sparkle
# Where osmates.com publishes the guide.
GUIDES=https://osmates.com/docs
# What the archive and the notes read, which a release takes from the commit alone; other files at the root are left
# alone. The code inputs are what a soak's record vouches for; the soak never runs the release scripts (ADR-0118).
CODE_INPUTS=(OSMates OSMatesWorker OSMatesDaemon OSMatesDaemonLauncher OSMatesCLI OSMatesRemoteHelper OSMatesAppLauncher
    OSMatesSBOMTool Icon OSMates.xcodeproj Packages osmates-agent Configs scripts ThirdParty ':(exclude)scripts/release')
BUILD_INPUTS=("${CODE_INPUTS[@]}" docs/releases)
# The official app's private package, which only the official build's checkout has (ADR-0164). A build with it keeps
# derived data of its own, as Xcode keeps a package graph per folder.
PRIVATE_EDITION="$ROOT/Packages/OSMatesEdition/Pro"
DERIVED="$ROOT/.build/release/xcode"
if [[ -f "$PRIVATE_EDITION/Package.swift" ]]; then
    DERIVED="$ROOT/.build/release/xcode-official"
fi
export SPARKLE_BIN="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin"
# What the release job uploads and publishes: the release's assets, its notes, the appcast and release.json.
STAGE="$ROOT/.build/release/publish"
# Set by a dry run, which lists in REFUSALS what a release would refuse and goes on.
DRY_RUN=""
REFUSALS=()

die() {
    echo "error: $*" >&2
    exit 1
}

setting() {
    sed -n "s/^$1 *= *//p" "$ROOT/Configs/Shared.xcconfig" | head -1
}

# The full name, which pkgbuild needs, of the one identity of that kind for the team.
identity() {
    security find-identity -v -p basic | sed -n "s/.*\"\($1: .* ($TEAM)\)\"$/\1/p" | head -1
}

identity_hashes() {
    security find-identity -v -p basic | sed -n "s/^ *[0-9]*) \([0-9A-F]\{40\}\) \"$1\"$/\1/p"
}

profile_of() {
    security cms -D -i "$1" 2>/dev/null
}

# profile_value <decoded profile> <key path>: an array prints as its count, data as base64.
profile_value() {
    plutil -extract "$2" raw -o - - <<<"$1" 2>/dev/null
}

# A key path would split an entitlement's name at its dots.
profile_entitlement() {
    plutil -extract Entitlements json -o - - <<<"$1" 2>/dev/null | jq -c --arg key "$2" '.[$key]'
}

# The portal writes "*" for an entitlement that takes any string or list, and a list's entry that ends in "*", such as
# the keychain access groups' "D7HJ5TFYCU.*", allows each string it starts (TN3125).
unauthorized() {
    plutil -extract Entitlements json -o - - <<<"$1" 2>/dev/null | jq -r --argjson want "$2" '
        def allows($claim): . as $allowed | $allowed == $claim
            or (($allowed | type == "string" and endswith("*"))
                and ($claim | type == "string" and startswith($allowed[:-1])));
        . as $profile
        | $want | to_entries[] | .key as $key | .value as $value | $profile[$key] as $have
        | select(($have == $value or ($have == "*" and ($value | type | . == "string" or . == "array"))
            or (($value | type) == "array" and ($have | type) == "array"
                and all($value[]; . as $claim | any($have[]; allows($claim))))) | not)
        | $key'
}

find_profiles() {
    local file
    FOUND_PROFILES=()
    for file in "$PROFILES"/*.provisionprofile; do
        if [[ -f "$file" && "$(profile_value "$(profile_of "$file")" Name)" == "$1" ]]; then
            FOUND_PROFILES+=("$file")
        fi
    done
}

profile_has_identity() {
    local profile="$1" identities count index hash
    identities="$(identity_hashes "$APPLICATION" | tr '[:upper:]' '[:lower:]')"
    count="$(profile_value "$profile" DeveloperCertificates)" || return 1
    for ((index = 0; index < count; index++)); do
        hash="$(profile_value "$profile" "DeveloperCertificates.$index" | base64 --decode | shasum -a 1)"
        hash="${hash%% *}"
        if grep -qxF "$hash" <<<"$identities"; then
            return 0
        fi
    done
    return 1
}

# missing_profile <whose> <name> <App ID> <what it must allow beside Enhanced Security's, JSON> <capabilities>:
# Xcode refuses a profile that lacks an entitlement of a capability its target claims.
missing_profile() {
    local whose="$1" name="$2" id="$3" entitlements="$4" capabilities="$5" file profile expires lacking
    local problem=""
    find_profiles "$name"
    if [[ ${#FOUND_PROFILES[@]} -eq 0 ]]; then
        problem="no profile in $PROFILES is named $name"
    elif [[ ${#FOUND_PROFILES[@]} -gt 1 ]]; then
        problem="${#FOUND_PROFILES[@]} profiles in $PROFILES are named $name; keep only the current one"
    else
        file="${FOUND_PROFILES[0]}"
        profile="$(profile_of "$file")"
        expires="$(profile_value "$profile" ExpirationDate)" || true
        if [[ "$(profile_value "$profile" ProvisionsAllDevices)" != true ]]; then
            problem="$file is not a Developer ID profile"
        elif [[ "$(profile_value "$profile" TeamIdentifier.0)" != "$TEAM" ]]; then
            problem="$file is not team $TEAM's"
        elif [[ "$(profile_entitlement "$profile" com.apple.application-identifier)" != "\"$TEAM.$id\"" ]]; then
            problem="$file is not for the App ID $id"
        elif [[ ! "$expires" > "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ]]; then
            problem="$file expired on ${expires:-no date}"
        elif ! lacking="$(unauthorized "$profile" "$(jq -cn --argjson want "$entitlements" \
            --argjson secure "$ENHANCED_SECURITY" '$want + $secure')")"; then
            problem="$file has entitlements jq cannot read"
        elif [[ -n "$lacking" ]]; then
            problem="$file lacks $(tr '\n' ' ' <<<"$lacking" | sed 's/ $//')"
        elif [[ -n "$APPLICATION" ]] && ! profile_has_identity "$profile"; then
            problem="$file lacks the certificate of $APPLICATION"
        fi
    fi
    if [[ -n "$problem" ]]; then
        echo "$whose provisioning profile ($problem): on the developer portal's Profiles page, make a" \
            "Developer ID profile named $name for the App ID $id, with its $capabilities and the Developer ID" \
            "Application certificate whose private key is in the keychain, and put it in $PROFILES"
    fi
}

missing_profiles() {
    missing_profile "the worker's" "$WORKER_PROFILE" "$WORKER_ID" \
        "{\"$USB_ENTITLEMENT\": true, \"$VIRTUALIZATION_ENTITLEMENT\": true}" \
        "USB accessory, Virtualization and Enhanced Security capabilities"
    # The App ID editor has no Keychain Sharing capability, and the group needs none: a profile of an explicit App ID
    # allows "D7HJ5TFYCU.*" (TN3125).
    missing_profile "osmatesd's" "$DAEMON_PROFILE" "$DAEMON_ID" \
        "$(jq -cn --arg group "$GROUPS_ENTITLEMENT" --argjson groups "$DAEMON_GROUPS" \
            --arg virtualization "$VIRTUALIZATION_ENTITLEMENT" --argjson icloud "$DAEMON_ICLOUD" \
            '{($group): $groups, ($virtualization): true} + $icloud')" \
        "iCloud (the container iCloud.com.osmates.OSMates), Virtualization and Enhanced Security capabilities"
    if official_app; then
        missing_profile "the official app's" "$APP_PROFILE" "$APP_ID" "{\"$DOMAINS_ENTITLEMENT\": $APP_DOMAINS}" \
            "Associated Domains and Enhanced Security capabilities"
    fi
}

notary_credentials() {
    if [[ -n "${NOTARY_API_KEY_ID:-}" ]]; then
        NOTARY=(--key "${NOTARY_API_KEY_PATH:-}" --key-id "$NOTARY_API_KEY_ID" --issuer "${NOTARY_API_ISSUER_ID:-}")
    else
        NOTARY=(--keychain-profile "$NOTARY_PROFILE")
    fi
}

# The files are named in the tag's release, and every build's SUFeedURL is the one feed both channels share and the
# Homebrew cask's livecheck reads (ADR-0127, ADR-0216), checked before the build so another address never costs one.
check_addresses() {
    [[ "$DOWNLOADS" =~ ^(https|file)://[^?#]*/$ ]] ||
        die "set OSMATES_DOWNLOADS to the URL the release's files are under, ending in /"
    if [[ -n "${TAG:-}" && -z "$DRY_RUN" && "$DOWNLOADS" != "$(downloads_of "$TAG")" ]]; then
        die "a release names its files in its GitHub release, $(downloads_of "$TAG"), not $DOWNLOADS"
    fi
    local feed
    feed="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$ROOT/OSMates/Info.plist" 2>/dev/null)" || feed=""
    [[ "$feed" == "$FEED" ]] || die "OSMates/Info.plist's SUFeedURL is '$feed', not every build's feed, $FEED"
}

appcast() {
    "$APPCAST" "$@"
}

# gate <step> [<argument>...]: a check that stops a release, which a dry run lists in REFUSALS and goes past, setting
# REFUSED.
gate() {
    REFUSED=""
    if [[ -z "$DRY_RUN" ]]; then
        "$@"
        return
    fi
    local output
    if ! output="$( ("$@") 2>&1)"; then
        REFUSED=1
        printf '%s\n' "$output" >&2
        output="$(sed -n 's/^error: //p' <<<"$output" | head -1)"
        REFUSALS+=("${output:-$1 failed}")
        echo "A release would refuse: ${output:-$1 failed}" >&2
    fi
}

# The release has its notes, and the tag's version is MARKETING_VERSION.
check_version() {
    [[ -f "$ROOT/docs/releases/$VERSION.md" ]] || die "docs/releases/$VERSION.md is missing: every release has notes"
    [[ "$(setting MARKETING_VERSION)" == "$VERSION" ]] ||
        die "MARKETING_VERSION in Configs/Shared.xcconfig is $(setting MARKETING_VERSION), not $VERSION"
}

check_tree() {
    git -C "$ROOT" diff --quiet HEAD -- || die "the tree has changes: a release builds a commit"
    local untracked
    untracked="$(git -C "$ROOT" ls-files --others --exclude-standard -- "${BUILD_INPUTS[@]}")"
    [[ -z "$untracked" ]] || die "the build would take files no commit has: $(tr '\n' ' ' <<<"$untracked")"
    [[ ! -e "$ROOT/Configs/Local.xcconfig" ]] || die "Configs/Local.xcconfig changes how the build is signed: move it away"
}

# Every credential a signed release needs, named when missing. The release job checks its secrets by name before it
# builds, and maps Sparkle's key into the appcast's step alone.
check_credentials() {
    local missing=() profile
    APPLICATION="$(identity "Developer ID Application")"
    INSTALLER="$(identity "Developer ID Installer")"
    [[ -n "$APPLICATION" ]] || missing+=("the Developer ID Application identity of team $TEAM in a keychain")
    [[ -n "$INSTALLER" ]] || missing+=("the Developer ID Installer identity of team $TEAM in a keychain")
    while IFS= read -r profile; do
        missing+=("$profile")
    done < <(missing_profiles)
    if [[ "${GITHUB_ACTIONS:-}" != true && -z "$SPARKLE_KEY" ]] &&
        ! security find-generic-password -s https://sparkle-project.org -a "$SPARKLE_ACCOUNT" >/dev/null 2>&1; then
        missing+=("Sparkle's private key: SPARKLE_PRIVATE_KEY, or generate_keys --account $SPARKLE_ACCOUNT in the login keychain")
    fi
    notary_credentials
    if ! xcrun notarytool history "${NOTARY[@]}" >/dev/null 2>&1; then
        if [[ -n "${NOTARY_API_KEY_ID:-}" ]]; then
            missing+=("notary credentials that work: NOTARY_API_KEY_PATH, NOTARY_API_KEY_ID and NOTARY_API_ISSUER_ID")
        else
            missing+=("notarytool's keychain profile $NOTARY_PROFILE: xcrun notarytool store-credentials $NOTARY_PROFILE")
        fi
    fi
    if [[ ${#missing[@]} -gt 0 ]]; then
        printf 'error: the release needs %s\n' "${missing[@]}" >&2
        exit 1
    fi
}

preflight() {
    gate check_addresses
    # The guide says the Windows agent is the build's own, unsigned.
    [[ -z "${OSMATES_WINDOWS_AGENT:-}" ]] ||
        die "a release ships the Windows agent it builds; unset OSMATES_WINDOWS_AGENT"
    gate check_version
    # Before the tree's check, which would take a private package at another commit for a change of the tree.
    gate check_edition
    gate check_aggregate_sources
    # A dry run builds without the private package, and checks what the official app needs all the same.
    EDITION="${DRY_RUN:+official}" gate check_pricing
    gate check_tree
    unsoaked_beta || gate soak_passed
    [[ -n "$DRY_RUN" ]] || check_credentials
    gate appcast fetch "$OUT/feed" "$VERSION" "$TAG"
    [[ -z "$REFUSED" ]] || touch "$OUT/no-feed"
    # dmgbuild, the SBOM's tool, the source archives and the validator, before the archive.
    "$DISK_IMAGE" prepare
    "$ROOT/scripts/build/sbom.sh" prepare
}

# The official app carries the account client and follows the editions on any version and channel. Only a beta before
# 1.0.0 may leave the private package out, and then runs everything (ADR-0164 point 5). EDITION official is what the
# release job builds, with the private package; open is a dry run's build, without it.
official_app() {
    case "${EDITION:-}" in
    official) return 0 ;;
    open) return 1 ;;
    esac
    [[ -z "${CHANNEL:-}" || -f "$PRIVATE_EDITION/Package.swift" ]] || ((10#${VERSION%%.*} >= 1))
}

pricing() {
    curl -fsS --max-redirs 0 --max-time 30 "$PRICING"
}

# Pro's codes, or Team's, which are every code, as docs/reference/edition-features.json names them.
edition_codes() {
    jq -c --arg edition "$1" '[.features[] | select($edition == "team" or .edition == $edition) | .code] | sort' \
        "$ROOT/docs/reference/edition-features.json"
}

# The codes the licenses of a plan for sale leave out: <prices> <plan> <codes>.
codes_left_out() {
    jq -r --arg plan "$2" --argjson codes "$3" '[.plans[] | select(.plan == $plan and .kind == "license")
        | $codes - (.features // [])] | add // [] | unique | join(", ")' <<<"$1"
}

# The official app gives what the account service sells: Pro's license lists every Pro code, and Team's, while Team is
# for sale, every code. The year of updates of Pro bought before 1.0.0 starts at a release from 1.0.0 on, which the
# license names in updates_from (ADR-0222).
check_pricing() {
    official_app || return 0
    local prices missing release
    prices="$(pricing)" || die "$PRICING doesn't answer, and the official app gives what it sells"
    jq -e '[.plans[] | select(.plan == "starter" and .kind == "license")] | length > 0' <<<"$prices" >/dev/null 2>&1 ||
        die "$PRICING sells no Pro license, which the official app gives"
    missing="$(codes_left_out "$prices" starter "$(edition_codes pro)")"
    [[ -z "$missing" ]] || die "Pro's license in $PRICING leaves out $missing"
    missing="$(codes_left_out "$prices" team "$(edition_codes team)")"
    [[ -z "$missing" ]] || die "Team's license in $PRICING leaves out $missing"
    ((10#${VERSION%%.*} < 1)) || return 0
    while IFS= read -r release; do
        [[ "$release" =~ ^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$ ]] && ! version_later 1.0.0 "$release" ||
            die "Pro's license in $PRICING has updates_from '$release': before 1.0.0, Pro's year of updates starts at a" \
                "release from 1.0.0 on"
    done < <(jq -r '.plans[] | select(.plan == "starter" and .kind == "license") | .updates_from // ""' <<<"$prices")
}

# The official app carries the private package at the commit this one records (ADR-0164).
check_edition() {
    official_app || return 0
    [[ -f "$PRIVATE_EDITION/Package.swift" ]] ||
        die "OSMates $VERSION${CHANNEL:+ $CHANNEL} is the official app, which needs the private package in" \
            "Packages/OSMatesEdition/Pro: see docs/development/building.md#editions"
    local mode kind recorded checked
    read -r mode kind recorded _ < <(git -C "$ROOT" ls-tree HEAD Packages/OSMatesEdition/Pro) || true
    [[ "${mode:-}" == 160000 && "${kind:-}" == commit ]] ||
        die "Packages/OSMatesEdition/Pro is not a submodule HEAD records, so the release could not be built again"
    checked="$(git -C "$PRIVATE_EDITION" rev-parse HEAD 2>/dev/null)" ||
        die "Packages/OSMatesEdition/Pro is not a checkout of the private package"
    [[ "$checked" == "$recorded" ]] ||
        die "Packages/OSMatesEdition/Pro is at $checked, not $recorded, which HEAD records"
    [[ -z "$(git -C "$PRIVATE_EDITION" status --porcelain)" ]] || die "Packages/OSMatesEdition/Pro has changes"
}

# The official app hands on WinFsp under plain GPLv3, so viofs' virtiofs.exe, which runs on WinFsp's DLL, goes with its
# source too, beside each release as WinFsp's does (ADR-0164 point 17).
check_aggregate_sources() {
    official_app || return 0
    jq -e '.sourceArchive.commit | strings | length == 40' "$ROOT/ThirdParty/virtio-win/component.json" >/dev/null ||
        die "ThirdParty/virtio-win/component.json names no sourceArchive for viofs, which the official app hands on" \
            "with WinFsp under GPLv3: see ThirdParty/virtio-win/README.md"
}

# The release commit's date, which Pro's year of updates covers a release by (ADR-0164).
release_date() {
    TZ=UTC0 git -C "$ROOT" log -1 --date=format-local:%Y-%m-%dT%H:%M:%SZ --format=%cd HEAD
}

record_field() {
    plutil -extract "$2" raw -o - "$ROOT/$1" 2>/dev/null
}

# The macOS SDK the release builds with, whose major is the current macOS (ADR-0221).
sdk_version() {
    xcrun --sdk macosx --show-sdk-version
}

# The major a release soaks on: its SDK's, whatever macOS the machine that builds runs. No Mac on the floor's major is
# kept (ADR-0221).
soak_majors() {
    local sdk
    sdk="$(sdk_version)" || die "xcrun names no macOS SDK"
    printf '%s\n' "${sdk%%.*}"
}

# A record's commit may differ from HEAD only outside the code inputs (ADR-0118).
soak_passed() {
    local file record commit changed system major majors passed=" " missing=() reasons=()
    majors="$(soak_majors)" || die "xcrun names no macOS SDK"
    for file in "$ROOT/docs/soak/$VERSION"/*.json; do
        [[ -f "$file" ]] || continue
        record="docs/soak/$VERSION/$(basename "$file")"
        system="$(record_field "$record" macOS)" || system=""
        if ! git -C "$ROOT" ls-files --error-unmatch -- "$record" >/dev/null 2>&1; then
            reasons+=("$record is not committed")
        elif [[ "$(record_field "$record" result)" != passed ]]; then
            reasons+=("$record did not pass")
        elif [[ "$(record_field "$record" partial)" != false ]]; then
            reasons+=("$record is of a partial soak")
        elif [[ "$(record_field "$record" build)" != release ]]; then
            reasons+=("$record soaked an installed app, not this tree's Release build")
        elif [[ "$(record_field "$record" clean)" != true ]]; then
            reasons+=("$record soaked a tree with changes in its code")
        elif ! commit="$(record_field "$record" commit)" ||
            ! git -C "$ROOT" merge-base --is-ancestor "$commit" HEAD 2>/dev/null; then
            reasons+=("$record soaked ${commit:-no commit}, which is not in HEAD's history")
        elif changed="$(git -C "$ROOT" diff --name-only "$commit" HEAD -- "${CODE_INPUTS[@]}")" && [[ -n "$changed" ]]
        then
            reasons+=("$record soaked $commit, and $(head -1 <<<"$changed") changed since")
        elif [[ ! "${system%%.*}" =~ ^[0-9]+$ ]]; then
            reasons+=("$record names no macOS")
        else
            passed+="${system%%.*} "
        fi
    done
    for major in $majors; do
        [[ "$passed" == *" $major "* ]] || missing+=("$major")
    done
    [[ ${#missing[@]} -gt 0 ]] || return 0
    die "docs/soak/$VERSION has no committed passing soak of this commit's code on macOS ${missing[*]}: run" \
        "scripts/release/release-soak.sh and commit its record (ADR-0118, ADR-0221)${reasons[*]:+; $(
            IFS=';'
            echo "${reasons[*]}"
        )}"
}

# A beta is not soaked, but a record committed for its version must still vouch for it (ADR-0118 point 17).
unsoaked_beta() {
    [[ "$CHANNEL" == beta && -z "$(git -C "$ROOT" ls-files -- "docs/soak/$VERSION/*.json")" ]]
}

export_options() {
    cp "$ROOT/Configs/ExportOptions.plist" "$1"
    if official_app; then
        /usr/libexec/PlistBuddy -c "Add :provisioningProfiles:$APP_ID string '$APP_PROFILE'" "$1"
    fi
}

# xcodebuild, whose output goes to OSMATES_BUILD_LOG when it is set: the log then shows its error lines alone, a file of
# the private package by its path and line, so that package's source stays out of a public log (ADR-0230).
logged_xcodebuild() {
    if [[ -z "${OSMATES_BUILD_LOG:-}" ]]; then
        xcodebuild "$@"
        return
    fi
    local status=0
    xcodebuild "$@" >>"$OSMATES_BUILD_LOG" 2>&1 || status=$?
    { grep -E '(^|: )(fatal )?error: ' "$OSMATES_BUILD_LOG" || true; } |
        sed -E 's#^.*(Packages/OSMatesEdition/Pro/[^:]*:[0-9]+):.*$#\1: error in the private package#' |
        awk '!seen[$0]++' | head -100 >&2
    return "$status"
}

# Packages resolve from the committed Package.resolved alone, so a release never takes a version no commit names. A
# dry run builds unsigned, without the private package.
archive() {
    local signing=()
    if [[ -n "$DRY_RUN" ]]; then
        signing=(CODE_SIGNING_ALLOWED=NO)
    else
        signing=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$APPLICATION" DEVELOPMENT_TEAM="$TEAM"
            OSMATES_INSTALLER_IDENTITY="$INSTALLER" OSMATES_WORKER_PROFILE="$WORKER_PROFILE"
            OSMATES_DAEMON_PROFILE="$DAEMON_PROFILE" OSMATES_DAEMON_ENTITLEMENTS="$DAEMON_ENTITLEMENTS")
        if official_app; then
            signing+=(OSMATES_APP_PROFILE="$APP_PROFILE" OSMATES_APP_ENTITLEMENTS="$APP_ENTITLEMENTS")
        fi
    fi
    logged_xcodebuild archive -project "$ROOT/OSMates.xcodeproj" -scheme OSMates -configuration Release \
        -destination "generic/platform=macOS" -derivedDataPath "$DERIVED" -archivePath "$OUT/OSMates.xcarchive" \
        -onlyUsePackageVersionsFromResolvedFile SPARKLE_PUBLIC_ED_KEY="$SPARKLE_PUBLIC_ED_KEY" \
        OSMATES_RELEASE_CHANNEL="$CHANNEL" OSMATES_RELEASE_DATE="$RELEASE_DATE" OSMATES_REPORTS_URL="$REPORTS_URL" \
        EXCLUDED_ARCHS="$EXCLUDED_ARCHS" "${signing[@]}" -quiet
    if [[ -n "$DRY_RUN" ]]; then
        mkdir -p "$OUT/export"
        ditto "$OUT/OSMates.xcarchive/Products/Applications/OSMates.app" "$OUT/export/OSMates.app"
        # generate_appcast skips an app whose signature does not verify.
        codesign --force --deep --sign - "$OUT/export/OSMates.app"
    else
        export_options "$OUT/ExportOptions.plist"
        logged_xcodebuild -exportArchive -archivePath "$OUT/OSMates.xcarchive" \
            -exportOptionsPlist "$OUT/ExportOptions.plist" -exportPath "$OUT/export" -quiet
    fi
    ditto -c -k --keepParent "$OUT/OSMates.xcarchive/dSYMs" "$OUT/OSMates-$VERSION-dSYMs.zip"
}

# A committed file the build changed, Package.resolved among them, is in no commit; what it adds is ignored or its own.
check_built_tree() {
    local changed
    changed="$(git -C "$ROOT" status --porcelain --untracked-files=no --ignore-submodules=untracked)"
    [[ -z "$changed" ]] || die "the build changed the tree, which no commit has: $(head -1 <<<"$changed")"
}

# What notarization asks of every executable: Developer ID, a secure timestamp, the hardened runtime and no
# get-task-allow.
check_code() {
    local signature entitlements
    signature="$(codesign -dvv "$1" 2>&1)"
    grep -q "^Authority=Developer ID Application: .* ($TEAM)$" <<<"$signature" ||
        die "$1 is not signed with the team's Developer ID Application identity"
    grep -q "^Timestamp=" <<<"$signature" || die "$1's signature has no secure timestamp"
    grep -Eq "^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime" <<<"$signature" ||
        die "$1 is not signed with the hardened runtime"
    entitlements="$(codesign -d --entitlements - --xml "$1" 2>/dev/null)" || die "$1's entitlements can't be read"
    if grep -q get-task-allow <<<"$entitlements"; then
        die "$1 has the get-task-allow entitlement"
    fi
}

check_package() {
    local result
    result="$(pkgutil --check-signature "$1" 2>&1)" || die "$1 is not signed: $result"
    grep -q "Developer ID Installer: .* ($TEAM)" <<<"$result" ||
        die "$1 is not signed with the team's Developer ID Installer identity"
    grep -q "Signed with a trusted timestamp" <<<"$result" || die "$1's signature has no trusted timestamp"
}

plist_is() {
    local value
    value="$(/usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null)" || die "$1 has no $2"
    [[ "$value" == "$3" ]] || die "$1's $2 is '$value', not '$3'"
}

# The app and its worker carry the release's channel, empty for the default one, which makes a build a beta
# (ADR-0092).
check_channel() {
    plist_is "$1/Contents/Info.plist" OSMatesReleaseChannel "$CHANNEL"
    plist_is "$1/Contents/Helpers/OSMatesWorker.app/Contents/Info.plist" OSMatesReleaseChannel "$CHANNEL"
}

# Xcode caches a manifest by its text, so check osmatesd's 10OSMatesPro symbols; only Debug reads TestEdition,
# TestAccount and TestMacOSVersion.
check_edition_reach() {
    local app="$1" daemon="$1/Contents/$DAEMON_PROGRAM" file default carries=no declares=no
    local document="$1/Contents/Resources/Acknowledgments/OSMates.spdx.json"
    if official_app && ! grep -q 10OSMatesPro "$daemon"; then
        die "osmatesd does not carry OSMatesPro: Xcode built from a manifest it had read without the private package." \
            "Run swift package purge-cache, then release again"
    fi
    grep -q 10OSMatesPro "$daemon" && carries=yes
    grep -q LicenseRef-OSMates-License-Agreement "$document" 2>/dev/null && declares=yes
    if [[ "$carries" == yes && "$declares" == no ]]; then
        die "osmatesd carries OSMatesPro, but $document does not declare the license agreement"
    elif [[ "$carries" == no && "$declares" == yes ]]; then
        die "$document declares the license agreement, but osmatesd does not carry OSMatesPro." \
            "Run swift package purge-cache, then release again"
    fi
    for file in "$app/Contents/MacOS/OSMates" "$app/Contents/Helpers/osmates" "$app/Contents/Helpers/osmates-remoted" \
        "$app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker" "$app/Contents/$LAUNCHER_PROGRAM" \
        "$app/$CORE"; do
        if grep -q 10OSMatesPro "$file"; then
            die "$file carries OSMatesPro: only osmatesd decides the edition (ADR-0164)"
        fi
    done
    for default in TestEdition TestAccount TestMacOSVersion; do
        for file in "$daemon" "$app/$CORE"; do
            if grep -q "$default" "$file"; then
                die "$file reads the $default default, which only a Debug osmatesd reads (ADR-0164, ADR-0221)"
            fi
        done
    done
}

# The floor every target, package and prebuilt library builds for, from the one setting (ADR-0221).
deployment_target() {
    local target
    target="$(sed -n 's/^MACOSX_DEPLOYMENT_TARGET *= *//p' "$ROOT/Configs/Shared.xcconfig" | head -1)"
    [[ "$target" =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "Configs/Shared.xcconfig gives no MACOSX_DEPLOYMENT_TARGET"
    printf '%s\n' "$target"
}

# Each slice's minimum macOS, as its build version load command names it.
minimums_of() {
    vtool -show-build "$1" 2>/dev/null | awk '$1 == "minos" { print $2 }'
}

# The libraries a Mach-O loads, one "<load command> <path>" a line.
loads_of() {
    otool -l "$1" 2>/dev/null | awk '$1 == "cmd" { command = $2 } $1 == "name" && command ~ /DYLIB$/ { print command, $2 }'
}

# The app's own programs and libraries, which run on this Mac; the macOS guest's tools run in a machine.
host_programs_of() {
    local file
    while IFS= read -r -d '' file; do
        [[ "$(file -b "$file")" == *Mach-O* ]] && printf '%s\n' "$file"
    done < <(find "$1" -type f ! -path "*/Contents/Resources/MacGuestTools/*" -print0)
}

# Whether version $1 is later than version $2, number by number.
version_later() {
    local index later earlier
    IFS=. read -ra later <<<"$1"
    IFS=. read -ra earlier <<<"$2"
    for index in 0 1 2 3; do
        if ((${later[index]:-0} != ${earlier[index]:-0})); then
            ((${later[index]:-0} > ${earlier[index]:-0})) && return 0
            return 1
        fi
    done
    return 1
}

# The floor in the app's plist and each helper app's, the worker's, its render server's and the launcher template's:
# LaunchServices refuses the app on an earlier macOS and names the version, so no OSMates code has to (ADR-0106). No
# program or library of the app's needs a later macOS, none OSMates builds has an Intel slice, as macOS 26 runs on Intel
# Macs too, and the frameworks macOS 27 added load weakly, so that a Mac on the floor launches each one and its code
# checks what it has (ADR-0221). Sparkle ships its framework universal.
check_minimum_macos() {
    local app="$1" target file minimum command path plist
    target="$(deployment_target)"
    for plist in "$app/Contents/Info.plist" "$app/Contents/Helpers/"*.app/Contents/Info.plist \
        "$app/Contents/$RENDER_SERVER/Contents/Info.plist"; do
        plist_is "$plist" LSMinimumSystemVersion "$target"
    done
    while IFS= read -r file; do
        while IFS= read -r minimum; do
            if version_later "$minimum" "$target"; then
                die "${file#"$app"/} needs macOS $minimum, a later macOS than the floor, $target"
            fi
        done < <(minimums_of "$file")
        [[ "$file" == */Sparkle.framework/* || " $(architectures_of "$file") " != *" x86_64 "* ]] ||
            die "${file#"$app"/} has an x86_64 slice, and OSMates runs on Apple silicon alone"
        while read -r command path; do
            case "$path" in
            */AccessoryAccess.framework/* | */DiskImageKit.framework/*)
                [[ "$command" == LC_LOAD_WEAK_DYLIB ]] ||
                    die "${file#"$app"/} loads $path with $command: macOS before 27 has no such framework"
                ;;
            esac
        done < <(loads_of "$file")
    done < <(host_programs_of "$app")
}

# App Shortcuts keep no preset parameter value, so four of them need four intent types (ADR-0180).
check_app_intents() {
    local metadata="$1/Contents/Resources/Metadata.appintents/extract.actionsdata" name
    [[ -f "$metadata" ]] || die "the app has no App Intents metadata"
    for name in StartMachineIntent ShutDownMachineIntent ForceStopMachineIntent SuspendMachineIntent TakeSnapshotIntent; do
        jq -e --arg name "$name" '.actions | has($name)' "$metadata" > /dev/null ||
            die "the App Intents metadata lacks $name"
    done
    jq -e '.entities | has("MachineEntity")' "$metadata" > /dev/null || die "the App Intents metadata lacks MachineEntity"
    jq -e '[.autoShortcuts[].actionIdentifier] | length == 4 and (unique | length) == 4' "$metadata" > /dev/null ||
        die "the app's App Shortcuts are not four on four intent types"
}

entitlements_of() {
    codesign -d --entitlements - --xml --architecture "$2" "$1" 2>/dev/null | plutil -convert json -o - - 2>/dev/null
}

architectures_of() {
    lipo -archs "$1"
}

# What a slice's load commands name: its own install name, the libraries it loads, its rpaths in order.
install_name_of() {
    otool -arch "$2" -D "$1" | sed 1d
}

libraries_of() {
    otool -arch "$2" -L "$1" | sed 1d | awk '{ print $1 }'
}

rpaths_of() {
    otool -arch "$2" -l "$1" | awk '$1 == "cmd" && $2 == "LC_RPATH" { getline; getline; print $2 }'
}

# The Objective-C names of the Swift classes a program's slices define, such as _TtC13OSMatesDomain7Machine. dyld_info
# names an executable's arm64e slice arm64e.v1, so it reads them all.
classes_of() {
    dyld_info -objc "$1" | sed -n 's/^ *@interface \([^ ]*\).*/\1/p'
}

# Each Swift module an image defines is named by a string of its own, its context descriptor's, which an image that only
# uses the module's types lacks; this covers the modules without a class too, such as OSMatesContracts.
strings_of() {
    strings -a "$1" | sort -u
}

# Every slice carries Enhanced Security's entitlements exactly as ENHANCED_SECURITY has them, so one added to the
# family, such as no-guard-objects, changes this check too (ADR-0181).
check_hardened_process() {
    local file="$1" architectures arch entitlements wrong
    architectures="$(architectures_of "$file")" && [[ -n "$architectures" ]] || die "$file is not a program lipo reads"
    for arch in $architectures; do
        entitlements="$(entitlements_of "$file" "$arch")" || die "$file's $arch slice has no entitlements"
        wrong="$(jq -r --argjson want "$ENHANCED_SECURITY" '
            with_entries(select(.key | startswith("com.apple.security.hardened-process"))) as $have
            | ($want + $have | keys[]) as $key | select($want[$key] != $have[$key]) | $key' <<<"$entitlements")" ||
            die "$file's $arch slice has entitlements jq cannot read"
        [[ -z "$wrong" ]] || die "$file's $arch slice does not have Enhanced Security's $(tr '\n' ' ' <<<"$wrong")"
    done
}

# Pointer authentication is the arm64e slice, which a process can run only when every library it loads has one:
# Sparkle's framework, the renderer's and the TPM's libraries are arm64 alone, so the app and the worker are too. The
# helpers are arm64e alone, which every macOS OSMates runs on runs with pointer authentication (ADR-0181).
check_enhanced_security() {
    local app="$1" entry program slices found
    for entry in "${PROGRAMS[@]}"; do
        IFS='|' read -r program slices _ <<<"$entry"
        [[ -n "$DRY_RUN" ]] || check_hardened_process "$app/Contents/$program"
        found="$(architectures_of "$app/Contents/$program")"
        [[ "$found" == "$slices" ]] || die "$program's slices are $found, not $slices (ADR-0181)"
    done
}

# One OSMatesCore.framework, in Contents/Frameworks, signed without entitlements, that defines each of its modules; each
# program with rpaths loads it by its install name through them, one without, the launcher template, loads no shared
# framework, and none loads anything else outside the system but Sparkle in the app; no program defines one of the
# framework's modules or a class of one (ADR-0220, ADR-0249).
check_shared_framework() {
    local app="$1" framework="$1/$CORE_FRAMEWORK" binary="$1/$CORE" copies found arch entry program slices rpaths
    local libraries others classes names module
    copies="$(find "$app" -name OSMatesCore.framework | sort)"
    [[ "$copies" == "$framework" ]] ||
        die "the app has OSMatesCore.framework at $(tr '\n' ' ' <<<"${copies:-no place}" | sed 's/ $//'), not once" \
            "in Contents/Frameworks"
    [[ -f "$binary" && "$(readlink "$framework/Versions/Current")" == A &&
        "$(readlink "$framework/OSMatesCore")" == Versions/Current/OSMatesCore ]] ||
        die "OSMatesCore.framework is not a versioned framework with Versions/A/OSMatesCore and its links"
    found="$(architectures_of "$binary")"
    [[ "$found" == "$CORE_SLICES" ]] || die "OSMatesCore.framework's slices are $found, not $CORE_SLICES"
    for arch in $CORE_SLICES; do
        found="$(install_name_of "$binary" "$arch")"
        [[ "$found" == "$CORE_INSTALL_NAME" ]] ||
            die "OSMatesCore.framework's $arch install name is $found, not $CORE_INSTALL_NAME"
        found="$(entitlements_of "$binary" "$arch")" || true
        [[ -z "$found" ]] || die "OSMatesCore.framework's $arch slice has entitlements, which only programs carry"
    done
    names="$(strings_of "$binary")"
    for module in "${CORE_MODULES[@]}"; do
        grep -qxF "$module" <<<"$names" ||
            die "OSMatesCore.framework does not name its module $module, so its absence elsewhere proves nothing"
    done
    for entry in "${PROGRAMS[@]}"; do
        IFS='|' read -r program slices rpaths <<<"$entry"
        for arch in $slices; do
            found="$(rpaths_of "$app/Contents/$program" "$arch" | tr '\n' ' ' | sed 's/ $//')"
            [[ "$found" == "$rpaths" ]] || die "$program's rpaths are ${found:-none}, not ${rpaths:-none}"
            libraries="$(libraries_of "$app/Contents/$program" "$arch")"
            if [[ -n "$rpaths" ]]; then
                grep -qxF "$CORE_INSTALL_NAME" <<<"$libraries" || die "$program does not load $CORE_INSTALL_NAME"
            elif grep -qxF "$CORE_INSTALL_NAME" <<<"$libraries"; then
                die "$program loads $CORE_INSTALL_NAME, which no rpath of its copies outside the app finds (ADR-0249)"
            fi
            others="$(grep -v -e '^/System/' -e '^/usr/lib/' <<<"$libraries" | grep -vxF "$CORE_INSTALL_NAME" || true)"
            if [[ "$program" == MacOS/OSMates ]]; then
                others="$(grep -vxF "$SPARKLE_INSTALL_NAME" <<<"$others" || true)"
            fi
            [[ -z "$others" ]] || die "$program loads $(head -1 <<<"$others"), outside the system and OSMatesCore"
        done
        classes="$(classes_of "$app/Contents/$program")"
        [[ -n "$classes" ]] || die "dyld_info lists no class of $program"
        names="$(strings_of "$app/Contents/$program")"
        for module in "${CORE_MODULES[@]}"; do
            if grep -Eq "^_TtC[A-Z]*${#module}$module" <<<"$classes"; then
                die "$program defines classes of $module, which OSMatesCore.framework holds (ADR-0220)"
            fi
            if grep -qxF "$module" <<<"$names"; then
                die "$program defines the module $module, which OSMatesCore.framework holds (ADR-0220)"
            fi
        done
    done
}

embeds_installed() {
    local whose="$1" embedded="$2" name="$3" uuid
    find_profiles "$name"
    [[ ${#FOUND_PROFILES[@]} -eq 1 ]] || die "$PROFILES has no single profile named $name"
    uuid="$(profile_value "$(profile_of "${FOUND_PROFILES[0]}")" UUID)" || true
    [[ -n "$uuid" && "$(profile_value "$(profile_of "$embedded")" UUID)" == "$uuid" ]] ||
        die "$whose embedded.provisionprofile is not the installed $name, ${FOUND_PROFILES[0]}"
}

# Fails when the slice has no entitlements, and prints null when it lacks this one.
claimed() {
    local program="$1" arch="$2" key="$3" entitlements
    entitlements="$(entitlements_of "$program" "$arch")" && [[ -n "$entitlements" ]] &&
        jq -c --arg key "$key" '.[$key]' <<<"$entitlements"
}

check_worker_profile() {
    local worker="$1/Contents/Helpers/OSMatesWorker.app" embedded architectures arch claims
    local program="$worker/Contents/MacOS/OSMatesWorker"
    embedded="$worker/Contents/embedded.provisionprofile"
    [[ -f "$embedded" ]] ||
        die "the worker has no embedded.provisionprofile, so macOS would not launch it with $USB_ENTITLEMENT"
    embeds_installed "the worker's" "$embedded" "$WORKER_PROFILE"
    architectures="$(architectures_of "$program")" && [[ -n "$architectures" ]] ||
        die "$program is not a program lipo reads"
    for arch in $architectures; do
        claims="$(claimed "$program" "$arch" "$USB_ENTITLEMENT")" || die "the worker's $arch slice has no entitlements"
        [[ "$claims" == true ]] || die "the worker's $arch slice does not claim $USB_ENTITLEMENT"
    done
}

# Only the official app's archive gets the profile and the domains (ADR-0212).
check_app_profile() {
    local program="$1/Contents/MacOS/OSMates" embedded="$1/Contents/embedded.provisionprofile" architectures arch
    local claims want
    architectures="$(architectures_of "$program")" && [[ -n "$architectures" ]] ||
        die "$program is not a program lipo reads"
    if ! official_app; then
        [[ ! -e "$embedded" ]] || die "the app has an embedded.provisionprofile, which only the official app carries"
        for arch in $architectures; do
            claims="$(claimed "$program" "$arch" "$DOMAINS_ENTITLEMENT")" ||
                die "the app's $arch slice has no entitlements"
            [[ "$claims" == null ]] ||
                die "the app's $arch slice claims $DOMAINS_ENTITLEMENT, which only the official app does"
        done
        return 0
    fi
    [[ -f "$embedded" ]] ||
        die "the official app has no embedded.provisionprofile, so macOS would not launch it with $DOMAINS_ENTITLEMENT"
    embeds_installed "the official app's" "$embedded" "$APP_PROFILE"
    want="$(jq -c sort <<<"$APP_DOMAINS")"
    for arch in $architectures; do
        claims="$(claimed "$program" "$arch" "$DOMAINS_ENTITLEMENT")" ||
            die "the official app's $arch slice has no entitlements"
        [[ "$(jq -c 'if type == "array" then sort else . end' <<<"$claims")" == "$want" ]] ||
            die "the official app's $arch slice claims $DOMAINS_ENTITLEMENT $claims, not $APP_DOMAINS"
    done
}

# wrong_icloud <entitlements>: the iCloud entitlements that aren't exactly osmatesd's.
wrong_icloud() {
    jq -r --argjson want "$DAEMON_ICLOUD" '
        with_entries(select(.key | startswith("com.apple.developer.icloud")
            or startswith("com.apple.developer.ubiquity"))) as $have
        | ($want + $have | keys[]) as $key | select($want[$key] != $have[$key]) | $key' <<<"$1"
}

# osmatesd is signed for the App ID its profile is for, and claims its own group and its own container's production
# environment alone (ADR-0260 point 21).
check_daemon_profile() {
    local program="$1/Contents/$DAEMON_PROGRAM" embedded="$1/Contents/$DAEMON_BUNDLE/Contents/embedded.provisionprofile"
    local architectures arch entitlements claims icloud
    [[ -f "$embedded" ]] ||
        die "osmatesd has no embedded.provisionprofile, so macOS would not launch it with $GROUPS_ENTITLEMENT"
    embeds_installed "osmatesd's" "$embedded" "$DAEMON_PROFILE"
    architectures="$(architectures_of "$program")" && [[ -n "$architectures" ]] ||
        die "$program is not a program lipo reads"
    for arch in $architectures; do
        entitlements="$(entitlements_of "$program" "$arch")" && [[ -n "$entitlements" ]] ||
            die "osmatesd's $arch slice has no entitlements"
        claims="$(jq -c '.["com.apple.application-identifier"]' <<<"$entitlements")" ||
            die "osmatesd's $arch slice has entitlements jq cannot read"
        [[ "$claims" == "\"$TEAM.$DAEMON_ID\"" ]] ||
            die "osmatesd's $arch slice claims com.apple.application-identifier $claims, not \"$TEAM.$DAEMON_ID\""
        claims="$(jq -c --arg key "$GROUPS_ENTITLEMENT" '.[$key]' <<<"$entitlements")"
        [[ "$claims" == "$DAEMON_GROUPS" ]] ||
            die "osmatesd's $arch slice claims $GROUPS_ENTITLEMENT $claims, not $DAEMON_GROUPS"
        icloud="$(wrong_icloud "$entitlements")"
        [[ -z "$icloud" ]] || die "osmatesd's $arch slice is wrong in $(tr '\n' ' ' <<<"$icloud" | sed 's/ $//'):" \
            "it claims CloudKit for iCloud.com.osmates.OSMates in Production alone (ADR-0260 point 21)"
    done
}

check_profiles() {
    local app="$1" others
    check_worker_profile "$app"
    check_daemon_profile "$app"
    check_app_profile "$app"
    others="$(find "$app" -name embedded.provisionprofile \
        ! -path "$app/Contents/Helpers/OSMatesWorker.app/Contents/embedded.provisionprofile" \
        ! -path "$app/Contents/$DAEMON_BUNDLE/Contents/embedded.provisionprofile" \
        ! -path "$app/Contents/embedded.provisionprofile")"
    [[ -z "$others" ]] ||
        die "$(head -1 <<<"$others") is a provisioning profile outside the app's, the worker's and osmatesd's"
}

# A launcher holds osmatesd and the worker to the team its Info.plist names, and takes any program for them when it
# names none. osmatesd signs each copy ad hoc with the template's entitlements, and macOS kills ad hoc code that claims
# a restricted one, so the template claims Enhanced Security's alone (ADR-0249).
check_launcher_template() {
    local info="$1/Contents/$LAUNCHER_TEMPLATE/Contents/Info.plist" program="$1/Contents/$LAUNCHER_PROGRAM"
    local architectures arch entitlements others
    plist_is "$info" OSMatesTeam "$TEAM"
    [[ -z "$DRY_RUN" ]] || return 0
    architectures="$(architectures_of "$program")" && [[ -n "$architectures" ]] ||
        die "$program is not a program lipo reads"
    for arch in $architectures; do
        entitlements="$(entitlements_of "$program" "$arch")" ||
            die "the launcher template's $arch slice has no entitlements"
        others="$(jq -r --argjson want "$ENHANCED_SECURITY" 'keys - ($want | keys) | .[]' <<<"$entitlements")" ||
            die "the launcher template's $arch slice has entitlements jq cannot read"
        [[ -z "$others" ]] ||
            die "the launcher template's $arch slice claims $(tr '\n' ' ' <<<"$others" | sed 's/ $//') beyond" \
                "Enhanced Security's, and osmatesd signs its copies ad hoc (ADR-0249)"
    done
}

# osmatesd's launcher runs arm64e alone, as the helpers do, loads the system's libraries alone, and claims Enhanced
# Security's entitlements alone, since no profile goes with a program outside a bundle (ADR-0181, ADR-0260 point 21).
check_daemon_launcher() {
    local program="$1/Contents/$DAEMON_LAUNCHER" found others
    found="$(architectures_of "$program")" || die "$program is not a program lipo reads"
    [[ "$found" == arm64e ]] || die "$DAEMON_LAUNCHER's slices are ${found:-none}, not arm64e (ADR-0181)"
    found="$(rpaths_of "$program" arm64e | tr '\n' ' ' | sed 's/ $//')"
    [[ -z "$found" ]] || die "$DAEMON_LAUNCHER has the rpaths $found, though it loads no framework"
    others="$(libraries_of "$program" arm64e | grep -v -e '^/System/' -e '^/usr/lib/' || true)"
    [[ -z "$others" ]] || die "$DAEMON_LAUNCHER loads $(head -1 <<<"$others"), outside the system"
    [[ -z "$DRY_RUN" ]] || return 0
    check_hardened_process "$program"
    others="$(entitlements_of "$program" arm64e |
        jq -r --argjson want "$ENHANCED_SECURITY" 'keys - ($want | keys) | .[]')" ||
        die "$DAEMON_LAUNCHER's arm64e slice has entitlements jq cannot read"
    [[ -z "$others" ]] ||
        die "$DAEMON_LAUNCHER claims $(tr '\n' ' ' <<<"$others" | sed 's/ $//') beyond Enhanced Security's, which no" \
            "profile allows a program outside a bundle (ADR-0260 point 21)"
}

# macOS confines each of the render server's programs by its own signature: one without the entitlement starts
# unconfined, and one that claims anything beside com.apple.security.inherit does not start (ADR-0254). Each of the 16
# slots has a container of its own, which the server it starts inherits (ADR-0255).
check_render_server() {
    local programs="$1/Contents/$RENDER_SERVER/Contents/MacOS" entry program want claims slot
    local entries=('virgl_render_server|{"com.apple.security.app-sandbox":true,"com.apple.security.inherit":true}')
    for ((slot = 1; slot <= 16; slot++)); do
        entries+=("slot-$slot|{\"com.apple.security.app-sandbox\":true}")
    done
    for entry in "${entries[@]}"; do
        IFS='|' read -r program want <<<"$entry"
        claims="$(entitlements_of "$programs/$program" arm64)" && [[ -n "$claims" ]] ||
            die "$program has no entitlements, so macOS would not confine it"
        claims="$(jq -cS . <<<"$claims")" || die "$program has entitlements jq cannot read"
        [[ "$claims" == "$want" ]] || die "$program claims $claims, not $want (ADR-0254)"
    done
}

# Only the app sends reports; the app carrying the module shows that the name survives the build (ADR-0126 point 2).
# `14OSMatesReports` starts the module's mangled and Objective-C class names, which the Info.plist key the app reads,
# OSMatesReportsURL, cannot match.
check_reports_reach() {
    local app="$1" file
    grep -q 14OSMatesReports "$app/Contents/MacOS/OSMates" ||
        die "OSMates does not carry OSMatesReports, so its absence elsewhere proves nothing"
    for file in "$app/Contents/$DAEMON_PROGRAM" "$app/Contents/Helpers/osmates" \
        "$app/Contents/Helpers/osmates-remoted" "$app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker" \
        "$app/Contents/$LAUNCHER_PROGRAM" "$app/$CORE"; do
        if grep -q 14OSMatesReports "$file"; then
            die "$file carries OSMatesReports: only the app sends reports (ADR-0126)"
        fi
    done
}

# The NIO markers are the modules' mangled-name prefixes; the helper must carry them for their absence to mean anything.
check_remote_reach() {
    local app="$1" helper="$1/Contents/Helpers/osmates-remoted" file
    grep -q 7NIOCore "$helper" || die "osmates-remoted does not carry NIOCore, so its absence elsewhere proves nothing"
    grep -q 4X509 "$helper" || die "osmates-remoted does not carry X509, so its absence elsewhere proves nothing"
    for file in "$app/Contents/MacOS/OSMates" "$app/Contents/$DAEMON_PROGRAM" "$app/Contents/Helpers/osmates" \
        "$app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker" "$app/Contents/$LAUNCHER_PROGRAM" \
        "$app/$CORE"; do
        if grep -q -e 7NIOCore -e 8NIOHTTP1 -e 12NIOWebSocket -e 20NIOTransportServices "$file"; then
            die "$file links SwiftNIO: only osmates-remoted does (ADR-0150)"
        fi
        if grep -q -e 11Hummingbird -e 15HummingbirdCore -e 18OpenAPIHummingbird "$file"; then
            die "$file links Hummingbird: only osmates-remoted does (ADR-0263)"
        fi
    done
    # Pinned for products of Hummingbird that nothing uses, so without a component (ComponentManifestTests).
    # Swift writes AsyncAlgorithms after another Async name as 0<letter>10Algorithms, which isn't Algorithms.
    if LC_ALL=C grep -qE '(^|[^A-Z])(6NIOSSL|8NIOHTTP2|15AsyncHTTPClient|12ConfigReader|10Algorithms|10RealModule)' \
        "$helper"; then
        die "osmates-remoted links a package that ThirdParty has no component for (ADR-0263)"
    fi
    # osmatesd's credential authority builds certificates with swift-certificates (ADR-0160).
    for file in "$app/Contents/MacOS/OSMates" "$app/Contents/Helpers/osmates" \
        "$app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker" "$app/Contents/$LAUNCHER_PROGRAM" \
        "$app/$CORE"; do
        if grep -q -e 4X509 -e 9SwiftASN1 -e CCryptoBoringSSL_ "$file"; then
            die "$file links swift-certificates or BoringSSL: only osmates-remoted and osmatesd do (ADR-0160, ADR-0263)"
        fi
    done
    # Debug builds alone read the test defaults that give the helper's dials a second identity (ADR-0279).
    for file in "$helper" "$app/Contents/MacOS/OSMates" "$app/Contents/$DAEMON_PROGRAM" \
        "$app/Contents/Helpers/osmates" "$app/$CORE"; do
        if grep -q OSMATES_REMOTE_TEST_ "$file"; then
            die "$file carries OSMATES_REMOTE_TEST_ defaults, which only a Debug build reads (ADR-0279)"
        fi
    done
}

# Debug builds alone have the Secure Boot switch for Windows clones, its 3D driver field (ADR-0193 point 11) and the apps-only view's check
# channel (ADR-0249 point 16).
check_debug_switches() {
    local app="$1" file name
    for file in "$app/Contents/MacOS/OSMates" "$app/Contents/$DAEMON_PROGRAM" "$app/Contents/Helpers/osmates" \
        "$app/Contents/Helpers/osmates-remoted" "$app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker" \
        "$app/Contents/$LAUNCHER_PROGRAM" "$app/$CORE"; do
        for name in DeveloperSecureBoot ownGraphicsDriver AppsOnlyCheck; do
            if grep -q "$name" "$file"; then
                die "$file carries $name, a switch which only a Debug build has (ADR-0193, ADR-0249)"
            fi
        done
    done
}

# The LaunchAgents of the update's bootstrap as update-bootstrap.json has them, each program signed with the identifier
# osmatesd requires of it, which every later release keeps, and the program that the earlier releases' osmatesd agents
# name (ADR-0093 point 4, ADR-0260 point 21).
check_bootstrap() {
    local app="$1" fixture="$ROOT/Packages/OSMatesKit/Tests/OSMatesXPCTests/Fixtures/update-bootstrap.json"
    local folder entry agent plist label program identifier signed
    folder="$(jq -r .launchAgent.folder "$fixture")"
    for entry in launchAgent:daemon loginAgent:login remoteAgent:remote; do
        agent="${entry%%:*}"
        plist="$(jq -r ".$agent.plist" "$fixture")"
        label="$(jq -r ".$agent.label" "$fixture")"
        program="$(jq -r ".$agent.bundleProgram" "$fixture")"
        identifier="$(jq -r ".launchAgent.signingIdentifiers.${entry#*:}" "$fixture")"
        [[ -f "$app/$folder/$plist" ]] || die "the app does not carry $folder/$plist"
        plist_is "$app/$folder/$plist" Label "$label"
        plist_is "$app/$folder/$plist" BundleProgram "$program"
        [[ -f "$app/$program" && -x "$app/$program" ]] || die "$plist names $program, which the app does not carry"
        signed="$(codesign -dv "$app/$program" 2>&1 | sed -n 's/^Identifier=//p')"
        [[ "$signed" == "$identifier" ]] || die "$program is signed as '$signed', not $identifier"
    done
    program="$(jq -r .launchAgent.earlierBundleProgram "$fixture")"
    identifier="$(jq -r .launchAgent.signingIdentifiers.daemon "$fixture")"
    [[ -f "$app/$program" && -x "$app/$program" ]] ||
        die "the app does not carry $program, which agents that a build before osmatesd's bundle registered name" \
            "(ADR-0260 point 21)"
    signed="$(codesign -dv "$app/$program" 2>&1 | sed -n 's/^Identifier=//p')"
    [[ "$signed" == "$identifier" ]] ||
        die "$program is signed as '$signed', not $identifier, so launchd would not run it for osmatesd's agents"
}

# Sparkle's key, which only a release's build carries, its checks, and the one feed of both channels (ADR-0083,
# ADR-0216).
check_sparkle() {
    local info="$1/Contents/Info.plist"
    plist_is "$info" SUPublicEDKey "$SPARKLE_PUBLIC_ED_KEY"
    plist_is "$info" SUFeedURL "$FEED"
    plist_is "$info" SUVerifyUpdateBeforeExtraction true
    plist_is "$info" SURequireSignedFeed true
    plist_is "$info" SUAllowsPackageUpdates false
}

# A dry run's build is unsigned, so it skips what reads a signature.
verify_app() {
    local app="$1" info="$1/Contents/Info.plist" resources="$1/Contents/Resources" file
    if [[ -z "$DRY_RUN" ]]; then
        codesign --verify --deep --strict --verbose=2 "$app"
        while IFS= read -r -d '' file; do
            if [[ "$(file -b "$file")" == Mach-O* ]]; then
                check_code "$file"
            fi
        done < <(find "$app/Contents" -type f -perm +111 -print0)
    fi
    for key in CFBundleShortVersionString CFBundleVersion; do
        plist_is "$info" "$key" "$VERSION"
    done
    check_sparkle "$app"
    plist_is "$info" OSMatesReportsURL "$REPORTS_URL"
    check_channel "$app"
    plist_is "$info" OSMatesReleaseDate "$RELEASE_DATE"
    check_edition_reach "$app"
    check_minimum_macos "$app"
    check_app_intents "$app"
    check_enhanced_security "$app"
    check_shared_framework "$app"
    [[ -n "$DRY_RUN" ]] || check_profiles "$app"
    check_launcher_template "$app"
    check_daemon_launcher "$app"
    [[ -n "$DRY_RUN" ]] || check_render_server "$app"
    check_reports_reach "$app"
    check_remote_reach "$app"
    check_debug_switches "$app"
    [[ -n "$DRY_RUN" ]] || check_bootstrap "$app"

    local package="$resources/MacGuestTools/OSMates Agent.pkg" expanded="$OUT/agent-package"
    [[ -n "$DRY_RUN" ]] || check_package "$package"
    rm -rf "$expanded"
    pkgutil --expand-full "$package" "$expanded"
    local bundle="$expanded/Payload/Library/Application Support/OSMates/OSMates Agent.app"
    local agent="$bundle/Contents/MacOS/osmates-agent"
    if [[ -z "$DRY_RUN" ]]; then
        codesign --verify --deep --strict --verbose=2 "$bundle"
        check_code "$bundle"
    fi
    # The worker hands guests the files GuestAgents.json names, by these digests (ADR-0040).
    local system path digest inner
    while IFS=$'\t' read -r system path digest inner; do
        [[ "$(shasum -a 256 "$resources/$path" | cut -d ' ' -f 1)" == "$digest" ]] ||
            die "$path is not the file GuestAgents.json names"
        if [[ "$system" == macOS ]]; then
            [[ "$(shasum -a 256 "$agent" | cut -d ' ' -f 1)" == "$inner" ]] ||
                die "the package's agent is not the one GuestAgents.json names"
        fi
    done < <(jq -r '.agents[] | [.system, .file, .sha256, .agentSHA256] | @tsv' "$resources/GuestAgents.json")
    rm -rf "$expanded"
}

make_dmg() {
    "$DISK_IMAGE" make "$OUT/export/OSMates.app" "$DMG"
    [[ -n "$DRY_RUN" ]] || codesign --sign "$APPLICATION" --timestamp "$DMG"
    hdiutil verify "$DMG"
}

notarize() {
    local status=0 id
    xcrun notarytool submit "$DMG" "${NOTARY[@]}" --wait --timeout 2h --output-format json \
        >"$OUT/notary-submission.json" || status=$?
    id="$(jq -r '.id // empty' "$OUT/notary-submission.json")"
    [[ -n "$id" ]] || die "notarytool did not submit $DMG (exit $status): $(cat "$OUT/notary-submission.json")"
    xcrun notarytool log "$id" "${NOTARY[@]}" "$OUT/notary-log.json"
    [[ "$(jq -r .status "$OUT/notary-log.json")" == Accepted ]] ||
        die "notarization of $DMG ended $(jq -r .status "$OUT/notary-log.json"): see $OUT/notary-log.json"
    jq -e '(.issues // []) | length == 0' "$OUT/notary-log.json" >/dev/null ||
        die "the notary log lists issues: see $OUT/notary-log.json"
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
}

verify_dmg() {
    local mount="$OUT/mount" assessment
    assessment="$(spctl --assess --type open --context context:primary-signature -vv "$DMG" 2>&1)" ||
        die "Gatekeeper refuses $DMG: $assessment"
    grep -q "source=Notarized Developer ID" <<<"$assessment" || die "$DMG is not notarized: $assessment"
    mkdir -p "$mount"
    diskutil image attach --readOnly --nobrowse --mountPoint "$mount" "$DMG" >/dev/null
    local status=0
    assessment="$(spctl --assess --type execute -vv "$mount/OSMates.app" 2>&1)" || status=$?
    codesign --verify --deep --strict "$mount/OSMates.app" || status=$?
    diskutil eject "$mount" >/dev/null
    [[ $status -eq 0 ]] || die "Gatekeeper refuses the app in $DMG: $assessment"
    grep -q "source=Notarized Developer ID" <<<"$assessment" || die "the app in $DMG is not notarized: $assessment"
}

# Homebrew's cask, which goes to the tap osmates/homebrew-tap by hand; a beta gets none (ADR-0127 point 9).
write_cask() {
    [[ -n "$CHANNEL" ]] || "$CASK" write "$DMG" "$OUT" >/dev/null
}

# The release's text and a link to the guide's known issues, then the SBOM and the source archives, then the release
# before on the channel, from the fetched appcast, in its own GitHub release, and the way back to it (ADR-0094).
notes() {
    local notes="$OUT/feed/OSMates-$VERSION.md" archive earlier earlier_url=""
    earlier="$(appcast earlier "$OUT/feed" ${CHANNEL:+"$CHANNEL"})"
    [[ -z "$earlier" ]] || earlier_url="$(appcast url "$OUT/feed" "$earlier")"
    {
        cat "$ROOT/docs/releases/$VERSION.md"
        printf '\n[Known issues](%s/known-issues)\n' "$GUIDES"
        printf '\n## Open-source software\n\n'
        printf -- '- [Software bill of materials](%sOSMates-%s.spdx.json), SPDX 2.3\n' "$DOWNLOADS" "$VERSION"
        for archive in "$OUT/beside"/*-source.tar.gz; do
            [[ -f "$archive" ]] || continue
            printf -- '- [%s](%s%s), the source of what OSMates carries under the GPL\n' "$(basename "$archive")" \
                "$DOWNLOADS" "$(basename "$archive")"
        done
        if [[ -n "$earlier" ]]; then
            printf '\n## Earlier version\n\n'
            printf -- '- [OSMates %s](%s), the release before this one\n' "$earlier" "$earlier_url"
            printf -- '- [Go back to an earlier version](%s/snapshots#go-back-to-an-earlier-version)\n' "$GUIDES"
        fi
    } >"$notes"
    # Every link has a scheme, as a trial feed's file:// links do.
    local relative
    relative="$(grep -oE '\]\([^)]*\)' "$notes" | grep -vE '^\]\([a-z][a-z0-9+.-]*:' || true)"
    [[ -z "$relative" ]] || die "the notes keep a relative link: $(head -1 <<<"$relative")"
}

# The pushed tag a release is built from: annotated, signed as GitHub verifies, of main's commit, and of no published
# release (ADR-0230).
check_tag() {
    local object commit verified
    parse_tag "$TAG"
    check_tag_channel "$TAG"
    # actions/checkout leaves an annotated tag lightweight.
    git -C "$ROOT" fetch --quiet --force origin "refs/tags/$TAG:refs/tags/$TAG" || die "origin has no tag $TAG"
    [[ "$(git -C "$ROOT" cat-file -t "refs/tags/$TAG")" == tag ]] ||
        die "$TAG is a lightweight tag: make tag makes a signed, annotated one"
    object="$(git -C "$ROOT" rev-parse "refs/tags/$TAG")"
    verified="$(gh api "repos/$REPOSITORY/git/tags/$object" --jq .verification.verified)" ||
        die "gh cannot read the tag $TAG"
    [[ "$verified" == true ]] ||
        die "GitHub does not verify $TAG's signature: sign it with a key of your GitHub account (git tag -s)"
    commit="$(git -C "$ROOT" rev-parse "$TAG^{commit}")"
    [[ "$(git -C "$ROOT" rev-parse HEAD)" == "$commit" ]] || die "the checkout is not $TAG's commit"
    check_version
    git -C "$ROOT" fetch --quiet origin refs/heads/main || die "cannot fetch main from origin"
    git -C "$ROOT" merge-base --is-ancestor "$commit" FETCH_HEAD || die "$TAG's commit is not on main"
    ! release_published "$TAG" ||
        die "a published release has $TAG: OSMates $VERSION is released, and the next release needs a new" \
            "MARKETING_VERSION"
    echo "$TAG is $commit."
}

# make tag on the release Mac: what needs no build, then a signed, annotated tag of main's commit, pushed, which starts
# the release job. The job builds the official app.
make_tag() {
    local commit
    parse_tag "$TAG"
    check_tag_channel "$TAG"
    EDITION=official
    git -C "$ROOT" fetch --quiet origin refs/heads/main || die "cannot fetch main from origin"
    commit="$(git -C "$ROOT" rev-parse HEAD)"
    [[ "$commit" == "$(git -C "$ROOT" rev-parse FETCH_HEAD)" ]] ||
        die "HEAD is not origin's main: a release tags main's commit, so check out main at origin/main"
    ! git -C "$ROOT" rev-parse --quiet --verify "refs/tags/$TAG" >/dev/null ||
        die "$TAG exists already: a version is released once"
    check_version
    check_tree
    check_aggregate_sources
    check_pricing
    unsoaked_beta || soak_passed
    OUT="$(mktemp -d)"
    appcast fetch "$OUT/feed" "$VERSION" "$TAG"
    rm -rf "$OUT"
    git -C "$ROOT" tag -s -m "OSMates $VERSION" "$TAG" "$commit"
    git -C "$ROOT" push origin "refs/tags/$TAG"
    echo "Pushed $TAG, which the release job builds: follow it with gh run watch -R $REPOSITORY," \
        "https://github.com/$REPOSITORY/actions/workflows/release.yml"
}

# A dry run's Ed25519 key: Sparkle's tools take its 32-byte seed, base64, and the archive its public half.
throwaway_key() {
    mkdir -p "$OUT/dry-run"
    xcrun --sdk macosx swift - >"$OUT/dry-run/sparkle-key" <<'SWIFT'
import CryptoKit
import Foundation

let key = Curve25519.Signing.PrivateKey()
print(key.rawRepresentation.base64EncodedString())
print(key.publicKey.rawRepresentation.base64EncodedString())
SWIFT
    SPARKLE_PUBLIC_ED_KEY="$(sed -n 2p "$OUT/dry-run/sparkle-key")"
    [[ -n "$SPARKLE_PUBLIC_ED_KEY" ]] || die "swift made no throwaway key"
}

prepare_release() {
    TAG="$1"
    parse_tag "$TAG"
    OUT="$ROOT/.build/release/$VERSION"
    DMG="$OUT/OSMates-$VERSION.dmg"
    [[ -n "$DOWNLOADS" ]] || DOWNLOADS="$(downloads_of "$TAG")"
}

# What the release job publishes, in STAGE: the assets, the notes, the appcast and release.json.
stage() {
    local file blob=""
    rm -rf "$STAGE"
    mkdir -p "$STAGE/assets"
    cp "$DMG" "$OUT/beside"/* "$STAGE/assets/"
    for file in "$OUT/notary-log.json" "$OUT/osmates.rb"; do
        [[ ! -f "$file" ]] || cp "$file" "$STAGE/"
    done
    [[ ! -f "$OUT/feed/OSMates-$VERSION.md" ]] || cp "$OUT/feed/OSMates-$VERSION.md" "$STAGE/notes.md"
    [[ ! -f "$OUT/feed/appcast.blob" ]] || blob="$(cat "$OUT/feed/appcast.blob")"
    jq -n --arg tag "$TAG" --arg version "$VERSION" --arg channel "$CHANNEL" --arg blob "$blob" \
        '{tag: $tag, version: $version, channel: $channel, prerelease: ($channel != ""), latest: ($channel == ""),
          appcastBlob: $blob}' >"$STAGE/release.json"
}

# A dry run's refusals go from build to feed in a file; the dry run fails at its end when there is any.
keep_refusals() {
    [[ ${#REFUSALS[@]} -eq 0 ]] || printf '%s\n' "${REFUSALS[@]}" >"$OUT/dry-run/refusals"
}

report() {
    local refusal earlier=()
    if [[ -f "$OUT/dry-run/refusals" ]]; then
        while IFS= read -r refusal; do
            earlier+=("$refusal")
        done <"$OUT/dry-run/refusals"
    fi
    REFUSALS=(${earlier[@]+"${earlier[@]}"} ${REFUSALS[@]+"${REFUSALS[@]}"})
    if [[ ${#REFUSALS[@]} -eq 0 ]]; then
        echo "A release of $TAG passes every check the dry run made." | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
        return 0
    fi
    {
        echo "A release of $TAG would refuse:"
        printf -- '- %s\n' "${REFUSALS[@]}"
    } | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
    exit 1
}

# release.sh build: the checks, the archive, the disk image, notarization, the SBOM and the notes, staged.
build_release() {
    prepare_release "$1"
    RELEASE_DATE="$(release_date)"
    rm -rf "$OUT"
    mkdir -p "$OUT"
    if [[ -n "$DRY_RUN" ]]; then
        EDITION=open
        gate check_tag_channel "$TAG"
        throwaway_key
    else
        check_tag_channel "$TAG"
        [[ "$(git -C "$ROOT" rev-parse --quiet --verify "$TAG^{commit}")" == "$(git -C "$ROOT" rev-parse HEAD)" ]] ||
            die "the checkout is not $TAG's commit: a release builds its tag"
    fi
    preflight
    archive
    gate check_built_tree
    verify_app "$OUT/export/OSMates.app"
    make_dmg
    if [[ -z "$DRY_RUN" ]]; then
        notarize
        verify_dmg
    fi
    write_cask
    OSMATES_DOWNLOADS="$DOWNLOADS" "$ROOT/scripts/build/sbom.sh" write "$DMG" "$OUT/beside"
    if [[ -f "$ROOT/docs/releases/$VERSION.md" ]]; then
        gate notes
    fi
    stage
    echo "OSMates $VERSION is staged in $STAGE."
    [[ -z "$DRY_RUN" ]] || keep_refusals
}

# release.sh feed: the appcast with the release, signed with Sparkle's key, the only step that has it.
write_feed() {
    prepare_release "$1"
    RELEASE_DATE="$(release_date)"
    [[ -f "$DMG" ]] || die "$DMG is missing: run release.sh build $TAG first"
    local key="$SPARKLE_KEY" delta
    [[ -z "$DRY_RUN" ]] || key="$(sed -n 1p "$OUT/dry-run/sparkle-key")"
    if [[ -f "$OUT/no-feed" ]]; then
        echo "No appcast: the release would stop at the published one."
    else
        SPARKLE_PRIVATE_KEY="$key" OSMATES_DOWNLOADS="$DOWNLOADS" OSMATES_RELEASE_DATE="$RELEASE_DATE" \
            OSMATES_APPCAST_DRY_RUN="$DRY_RUN" gate appcast write "$DMG" "$OUT/feed" ${CHANNEL:+"$CHANNEL"}
        if [[ -z "$REFUSED" ]]; then
            cp "$OUT/feed/appcast.xml" "$STAGE/appcast.xml"
            for delta in "$OUT/feed/OSMates$VERSION-"*.delta; do
                [[ ! -f "$delta" ]] || cp "$delta" "$STAGE/assets/"
            done
            echo "The appcast with OSMates $VERSION is $STAGE/appcast.xml."
        fi
    fi
    if [[ -n "$DRY_RUN" ]]; then
        report
    elif [[ -z "$CHANNEL" ]]; then
        echo "$STAGE/osmates.rb is its Homebrew cask: once the release is published, commit it to" \
            "osmates/homebrew-tap as docs/development/releasing.md says."
    fi
}

# release.sh dsyms: osmatesd's dSYM carries the private package's debug information, so the release keeps the dSYMs
# encrypted to a key whose private half stays on the release Mac.
encrypt_dsyms() {
    prepare_release "$1"
    local recipient="${DSYM_RECIPIENT:-}" zip="$OUT/OSMates-$VERSION-dSYMs.zip"
    [[ "$recipient" =~ ^age1[02-9ac-hj-np-z]{58}$ ]] ||
        die "DSYM_RECIPIENT is '$recipient', not the public key of age the dSYMs are encrypted to, age1..."
    [[ -f "$zip" ]] || die "$zip is missing: run release.sh build $TAG first"
    command -v age >/dev/null || die "age is not on the PATH: brew install age"
    age --encrypt --recipient "$recipient" --output "$STAGE/assets/OSMates-$VERSION-dSYMs.zip.age" "$zip"
    echo "The dSYMs are $STAGE/assets/OSMates-$VERSION-dSYMs.zip.age."
}

usage() {
    echo "usage: $0 tag <tag> | check-tag <tag> | build [--dry-run] <tag> | feed [--dry-run] <tag> | dsyms <tag>" >&2
    exit 64
}

main() {
    local command="${1:-}"
    [[ $# -eq 0 ]] || shift
    case "$command" in
    build | feed)
        if [[ "${1:-}" == --dry-run ]]; then
            DRY_RUN=1
            shift
        fi
        ;;
    tag | check-tag | dsyms) ;;
    *) usage ;;
    esac
    [[ $# -eq 1 ]] || usage
    # Only Sparkle's tools get the private key, not the build and the build scripts of the agent's dependencies.
    SPARKLE_KEY="${SPARKLE_PRIVATE_KEY:-}"
    unset SPARKLE_PRIVATE_KEY
    case "$command" in
    tag)
        TAG="$1"
        make_tag
        ;;
    check-tag)
        TAG="$1"
        check_tag
        ;;
    build) build_release "$1" ;;
    feed) write_feed "$1" ;;
    dsyms) encrypt_dsyms "$1" ;;
    esac
}

# Sourced, it only defines the steps, for trying one of them.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
