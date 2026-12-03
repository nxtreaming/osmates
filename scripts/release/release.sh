#!/usr/bin/env bash
set -euo pipefail

# Usage: release.sh <version> [beta]
# Signs, notarizes and staples the DMG and writes the appcast in .build/release/<version> (ADR-0083), and puts the
# release's SPDX document and the source archives beside the DMG in feed/ (ADR-0087). Sparkle shows the release's notes
# in docs/releases, then the known issues of osmates/docs (ADR-0214), then the open-source links (ADR-0092), then the
# release before on the channel (ADR-0094). A release on the default channel also gets its Homebrew cask, osmates.rb
# (ADR-0127). OSMATES_DOCS is a checkout of osmates/docs to read them from instead of GitHub, and OSMATES_DOCS_COMMIT
# the commit, by default its HEAD or GitHub's main.
# OSMATES_DOWNLOADS is the URL the appcast and the notes name the files under, which `make release` sets, and the app's
# SUFeedURL is the appcast there, on either channel; the R2_* values reach appcast.sh alone, which reads the published
# appcast (ADR-0216).

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# Beside this script, also when a test sources it with another ROOT.
APPCAST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/appcast.sh"
CASK="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cask.sh"
DISK_IMAGE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/dmg.sh"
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
# macOS launches an app that claims associated domains only with a profile that allows them (ADR-0212).
APP_PROFILE="OSMates Developer ID"
APP_ID=com.osmates.OSMates
APP_ENTITLEMENTS=OSMates/OSMatesOfficial.entitlements
DOMAINS_ENTITLEMENT=com.apple.developer.associated-domains
APP_DOMAINS='["webcredentials:account.tablepro.app","applinks:account.tablepro.app","applinks:osmates.com"]'
# The site's file that names the app for a question's https link, which the official app claims (ADR-0077 point 8).
ASSOCIATION=https://osmates.com/.well-known/apple-app-site-association
# The account service's prices, the plans the official app is sold with (ADR-0212 point 19).
PRICING=https://api.osmates.com/v2/pricing
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
# Xcode builds every package for arm64e.x1 too, checked pointer arithmetic, which no program of OSMates takes; the
# archive leaves it out of the packages and so of the shared framework (ADR-0220). It replaces
# Configs/Shared.xcconfig's, so it keeps x86_64 out too (ADR-0221).
EXCLUDED_ARCHS="x86_64 arm64e.x1"
DOWNLOADS="${OSMATES_DOWNLOADS:-}"
# The bucket's R2_* values, which main takes out of the environment for appcast.sh alone.
R2_ENV=()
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
# The five programs, their slices and the rpaths they find the shared framework by, in order. The helpers run arm64e
# alone, with pointer authentication; the app and the worker load Sparkle's and the renderer's libraries, which are
# arm64 alone (ADR-0181, ADR-0220).
PROGRAMS=(
    "MacOS/OSMates|arm64|@executable_path/../Frameworks"
    "Helpers/osmatesd|arm64e|@executable_path/../Frameworks"
    "Helpers/osmates|arm64e|@executable_path/../Frameworks"
    "Helpers/osmates-remoted|arm64e|@executable_path/../Frameworks"
    "Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker|arm64|@executable_path/../Frameworks @executable_path/../../../../Frameworks"
)
# The framework the app embeds once and every program loads, and its Swift modules, which no program may define: a module
# linked twice would run as two copies (ADR-0220).
CORE_FRAMEWORK=Contents/Frameworks/OSMatesCore.framework
CORE=$CORE_FRAMEWORK/Versions/A/OSMatesCore
CORE_INSTALL_NAME=@rpath/OSMatesCore.framework/Versions/A/OSMatesCore
CORE_SLICES="arm64 arm64e"
CORE_MODULES=(OSMatesDomain OSMatesApplication OSMatesProcess OSMatesPlatform OSMatesContracts OSMatesXPC OSMatesAPI
    OSMatesMCP OSMatesClients OSMatesStorage OSMatesVision OSMatesSSH OSMatesVmnet)
# Sparkle's framework, which only the app loads beside the shared one.
SPARKLE_INSTALL_NAME=@rpath/Sparkle.framework/Versions/B/Sparkle
# Where osmates.com publishes the guide, and the page on the unsigned Windows agent that every release's notes link
# from its known issue (ADR-0089, ADR-0092).
GUIDES=https://osmates.com/docs
WINDOWS_AGENT_GUIDE=$GUIDES/windows-guest-agent
DOCS_REPOSITORY=osmates/docs
# What the archive and the notes read, which a release takes from the commit alone; other files at the root are left
# alone. The code inputs are what a soak's record vouches for (ADR-0118).
CODE_INPUTS=(OSMates OSMatesWorker OSMatesDaemon OSMatesCLI OSMatesRemoteHelper OSMatesSBOMTool Icon OSMates.xcodeproj
    Packages osmates-agent Configs scripts ThirdParty)
BUILD_INPUTS=("${CODE_INPUTS[@]}" docs/releases)
# The official app's private package, which only the official build's checkout has (ADR-0164). A build with it keeps
# derived data of its own, as Xcode keeps a package graph per folder.
PRIVATE_EDITION="$ROOT/Packages/OSMatesEdition/Pro"
DERIVED="$ROOT/.build/release/xcode"
if [[ -f "$PRIVATE_EDITION/Package.swift" ]]; then
    DERIVED="$ROOT/.build/release/xcode-official"
fi
export SPARKLE_BIN="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin"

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

# The portal writes "*" for an entitlement that takes any string or list.
unauthorized() {
    plutil -extract Entitlements json -o - - <<<"$1" 2>/dev/null | jq -r --argjson want "$2" '. as $profile
        | $want | to_entries[] | .key as $key | .value as $value | $profile[$key] as $have
        | select(($have == $value or ($have == "*" and ($value | type | . == "string" or . == "array"))
            or (($value | type) == "array" and ($have | type) == "array" and ($value - $have | length) == 0)) | not)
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

# Xcode refuses a profile without Enhanced Security's entitlements for a target that claims them.
missing_profile() {
    local whose="$1" name="$2" id="$3" entitlement="$4" value="$5" capability="$6" file profile expires lacking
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
        elif ! lacking="$(unauthorized "$profile" "$(jq -cn --arg key "$entitlement" --argjson value "$value" \
            --argjson secure "$ENHANCED_SECURITY" '{($key): $value} + $secure')")"; then
            problem="$file has entitlements jq cannot read"
        elif [[ -n "$lacking" ]]; then
            problem="$file lacks $(tr '\n' ' ' <<<"$lacking" | sed 's/ $//')"
        elif [[ -n "$APPLICATION" ]] && ! profile_has_identity "$profile"; then
            problem="$file lacks the certificate of $APPLICATION"
        fi
    fi
    if [[ -n "$problem" ]]; then
        echo "$whose provisioning profile ($problem): on the developer portal's Profiles page, make a" \
            "Developer ID profile named $name for the App ID $id, with its $capability and Enhanced Security" \
            "capabilities and the Developer ID Application certificate whose private key is in the keychain, and" \
            "put it in $PROFILES"
    fi
}

missing_profiles() {
    missing_profile "the worker's" "$WORKER_PROFILE" "$WORKER_ID" "$USB_ENTITLEMENT" true "USB accessory"
    if official_app; then
        missing_profile "the official app's" "$APP_PROFILE" "$APP_ID" "$DOMAINS_ENTITLEMENT" "$APP_DOMAINS" \
            "Associated Domains"
    fi
}

notary_credentials() {
    if [[ -n "${NOTARY_API_KEY_ID:-}" ]]; then
        NOTARY=(--key "${NOTARY_API_KEY_PATH:-}" --key-id "$NOTARY_API_KEY_ID" --issuer "${NOTARY_API_ISSUER_ID:-}")
    else
        NOTARY=(--keychain-profile "$NOTARY_PROFILE")
    fi
}

# The downloads are https and hold the appcast the app's literal SUFeedURL and the Homebrew cask's livecheck read
# (ADR-0127, ADR-0216), checked before the build so another address never costs one.
check_addresses() {
    [[ "$DOWNLOADS" =~ ^https://[^/?#]+/([^?#]*/)?$ ]] ||
        die "set OSMATES_DOWNLOADS to the https URL the appcast names its files under, ending in /"
    local feed
    feed="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$ROOT/OSMates/Info.plist" 2>/dev/null)" || feed=""
    [[ "$feed" == "${DOWNLOADS}appcast.xml" ]] ||
        die "OSMates/Info.plist's SUFeedURL is '$feed', not the appcast at OSMATES_DOWNLOADS, ${DOWNLOADS}appcast.xml"
}

# Bash 3.2 takes an empty array for an unset one.
appcast() {
    env ${R2_ENV[@]+"${R2_ENV[@]}"} "$APPCAST" "$@"
}

preflight() {
    check_addresses
    # The notes say the Windows agent is the build's own, unsigned.
    [[ -z "${OSMATES_WINDOWS_AGENT:-}" ]] ||
        die "a release ships the Windows agent it builds; unset OSMATES_WINDOWS_AGENT"
    [[ -f "$ROOT/docs/releases/$VERSION.md" ]] || die "docs/releases/$VERSION.md is missing: every release has notes"
    [[ "$(setting MARKETING_VERSION)" == "$VERSION" ]] ||
        die "MARKETING_VERSION in Configs/Shared.xcconfig is $(setting MARKETING_VERSION), not $VERSION"
    # Before the tree's check, which would take a private package at another commit for a change of the tree.
    check_edition
    check_aggregate_sources
    check_association
    check_pricing
    git -C "$ROOT" diff --quiet HEAD -- || die "the tree has changes: a release builds a commit"
    local untracked
    untracked="$(git -C "$ROOT" ls-files --others --exclude-standard -- "${BUILD_INPUTS[@]}")"
    [[ -z "$untracked" ]] || die "the build would take files no commit has: $(tr '\n' ' ' <<<"$untracked")"
    soak_passed
    local missing=()
    APPLICATION="$(identity "Developer ID Application")"
    INSTALLER="$(identity "Developer ID Installer")"
    [[ -n "$APPLICATION" ]] || missing+=("the Developer ID Application identity of team $TEAM in a keychain")
    [[ -n "$INSTALLER" ]] || missing+=("the Developer ID Installer identity of team $TEAM in a keychain")
    local profile
    while IFS= read -r profile; do
        missing+=("$profile")
    done < <(missing_profiles)
    if [[ -z "$SPARKLE_KEY" ]] &&
        ! security find-generic-password -s https://sparkle-project.org -a "$SPARKLE_ACCOUNT" >/dev/null 2>&1; then
        missing+=("Sparkle's private key: SPARKLE_PRIVATE_KEY, or generate_keys --account $SPARKLE_ACCOUNT in the login keychain")
    fi
    local entry
    for entry in ${R2_ENV[@]+"${R2_ENV[@]}"}; do
        [[ -n "${entry#*=}" ]] ||
            missing+=("${entry%%=*} of the R2 API token for the bucket, which holds the published appcast")
    done
    command -v aws >/dev/null || missing+=("the AWS CLI, which reads the bucket: brew install awscli")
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
    known_issues
    appcast fetch "$OUT/feed" "$VERSION"
    # dmgbuild, the SBOM's tool, the source archives and the validator, before the archive.
    "$DISK_IMAGE" prepare
    "$ROOT/scripts/build/sbom.sh" prepare
}

# guide/known-issues.md of osmates/docs at one commit, which docs.json records beside the notes.
known_issues() {
    local commit main file=guide/known-issues.md ref="${OSMATES_DOCS_COMMIT:-}"
    if [[ -n "${OSMATES_DOCS:-}" ]]; then
        commit="$(git -C "$OSMATES_DOCS" rev-parse --verify --quiet "${ref:-HEAD}^{commit}" 2>/dev/null)" ||
            die "OSMATES_DOCS has no commit ${ref:-HEAD} of $DOCS_REPOSITORY: $OSMATES_DOCS"
        # A branch or an unpushed commit would put known issues nobody can see in the notes.
        main="$(git -C "$OSMATES_DOCS" rev-parse --verify --quiet origin/main ||
            git -C "$OSMATES_DOCS" rev-parse --verify --quiet main)" ||
            die "OSMATES_DOCS has no main branch: $OSMATES_DOCS"
        git -C "$OSMATES_DOCS" merge-base --is-ancestor "$commit" "$main" ||
            die "$commit isn't on the main branch of $DOCS_REPOSITORY; fetch, or pick a commit on main"
        git -C "$OSMATES_DOCS" show "$commit:$file" >"$OUT/known-issues.md" 2>/dev/null ||
            die "$DOCS_REPOSITORY has no $file at $commit"
    else
        commit="$(gh api "repos/$DOCS_REPOSITORY/commits/${ref:-main}" --jq .sha)" ||
            die "gh cannot read $DOCS_REPOSITORY at ${ref:-main}; set OSMATES_DOCS to a checkout of it"
        gh api -H "Accept: application/vnd.github.raw+json" \
            "repos/$DOCS_REPOSITORY/contents/$file?ref=$commit" >"$OUT/known-issues.md" ||
            die "$DOCS_REPOSITORY has no $file at $commit"
    fi
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "$DOCS_REPOSITORY gave no commit: $commit"
    [[ "$(head -n 1 "$OUT/known-issues.md")" == "# "* ]] ||
        die "$file at $commit doesn't start with its title, which the notes leave out"
    jq -n --arg repository "$DOCS_REPOSITORY" --arg commit "$commit" '{repository: $repository, commit: $commit}' \
        >"$OUT/docs.json"
}

# The official app carries the account client and follows the editions on any version and channel. Only a beta before
# 1.0.0 may leave the private package out, and then runs everything (ADR-0164 point 5).
official_app() {
    [[ -z "${CHANNEL:-}" || -f "$PRIVATE_EDITION/Package.swift" ]] || ((10#${VERSION%%.*} >= 1))
}

association() {
    curl -fsS --max-redirs 0 --max-time 30 "$ASSOCIATION"
}

# Without it, a question's link from the official app opens a browser at a page the site doesn't serve.
check_association() {
    official_app || return 0
    local file
    file="$(association)" || die "osmates.com serves no $ASSOCIATION, which the official app's question links need"
    jq -e --arg id "$TEAM.$APP_ID" '[.applinks.details[]? | select(.appIDs | index($id))
        | .components[]? | .["/"] | select(startswith("/approval/"))] | length > 0' <<<"$file" >/dev/null 2>&1 ||
        die "$ASSOCIATION does not name $TEAM.$APP_ID for /approval/, which the official app's question links need"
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
# for sale, every code. Before 1.0.0 Pro is sold as early access, whose year of updates starts at a release from 1.0.0
# on, which the license names in updates_from (ADR-0222).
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
            die "Pro's license in $PRICING has updates_from '$release': before 1.0.0 Pro is early access, whose year" \
                "of updates starts at a release from 1.0.0 on"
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

# This Mac's macOS, the current one a release is made on.
this_macos() {
    sw_vers -productVersion
}

# The majors a release runs on: the floor's and the current one (ADR-0221).
soak_majors() {
    local floor current
    floor="$(deployment_target)"
    current="$(this_macos)"
    printf '%s\n' "${floor%%.*}" "${current%%.*}" | sort -nu
}

# A record's commit may differ from HEAD only outside the code inputs (ADR-0118); each supported major needs one
# (ADR-0221).
soak_passed() {
    local file record commit changed system major passed=" " missing=() reasons=()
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
    for major in $(soak_majors); do
        [[ "$passed" == *" $major "* ]] || missing+=("$major")
    done
    [[ ${#missing[@]} -gt 0 ]] || return 0
    die "docs/soak/$VERSION has no committed passing soak of this commit's code on macOS ${missing[*]}: run" \
        "scripts/release/release-soak.sh on a Mac on each and commit its record (ADR-0118, ADR-0221)${reasons[*]:+; $(
            IFS=';'
            echo "${reasons[*]}"
        )}"
}

export_options() {
    cp "$ROOT/Configs/ExportOptions.plist" "$1"
    if official_app; then
        /usr/libexec/PlistBuddy -c "Add :provisioningProfiles:$APP_ID string '$APP_PROFILE'" "$1"
    fi
}

archive() {
    local signing=()
    if official_app; then
        signing=(OSMATES_APP_PROFILE="$APP_PROFILE" OSMATES_APP_ENTITLEMENTS="$APP_ENTITLEMENTS")
    fi
    xcodebuild archive -project "$ROOT/OSMates.xcodeproj" -scheme OSMates -configuration Release \
        -destination "generic/platform=macOS" -derivedDataPath "$DERIVED" -archivePath "$OUT/OSMates.xcarchive" \
        CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$APPLICATION" DEVELOPMENT_TEAM="$TEAM" \
        OSMATES_INSTALLER_IDENTITY="$INSTALLER" SPARKLE_PUBLIC_ED_KEY="$SPARKLE_PUBLIC_ED_KEY" \
        OSMATES_RELEASE_CHANNEL="$CHANNEL" OSMATES_RELEASE_DATE="$RELEASE_DATE" OSMATES_REPORTS_URL="$REPORTS_URL" \
        OSMATES_WORKER_PROFILE="$WORKER_PROFILE" EXCLUDED_ARCHS="$EXCLUDED_ARCHS" ${signing[@]+"${signing[@]}"} -quiet
    export_options "$OUT/ExportOptions.plist"
    xcodebuild -exportArchive -archivePath "$OUT/OSMates.xcarchive" \
        -exportOptionsPlist "$OUT/ExportOptions.plist" -exportPath "$OUT/export" -quiet
    ditto -c -k --keepParent "$OUT/OSMates.xcarchive/dSYMs" "$OUT/OSMates-$VERSION-dSYMs.zip"
}

# What notarization asks of every executable: Developer ID, a secure timestamp, the hardened runtime and no
# get-task-allow.
check_code() {
    local signature
    signature="$(codesign -dvv "$1" 2>&1)"
    grep -q "^Authority=Developer ID Application: .* ($TEAM)$" <<<"$signature" ||
        die "$1 is not signed with the team's Developer ID Application identity"
    grep -q "^Timestamp=" <<<"$signature" || die "$1's signature has no secure timestamp"
    grep -Eq "^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime" <<<"$signature" ||
        die "$1 is not signed with the hardened runtime"
    if codesign -d --entitlements - --xml "$1" 2>/dev/null | grep -q get-task-allow; then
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
    local app="$1" daemon="$1/Contents/Helpers/osmatesd" file default carries=no declares=no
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
        "$app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker" "$app/$CORE"; do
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

# The floor in both plists: LaunchServices refuses the app on an earlier macOS and names the version, so no OSMates
# code has to (ADR-0106). No program or library of the app's needs a later macOS, none OSMates builds has an Intel
# slice, as macOS 26 runs on Intel Macs too, and the frameworks macOS 27 added load weakly, so that a Mac on the floor
# launches each one and its code checks what it has (ADR-0221). Sparkle ships its framework universal.
check_minimum_macos() {
    local app="$1" target file minimum command path
    target="$(deployment_target)"
    plist_is "$app/Contents/Info.plist" LSMinimumSystemVersion "$target"
    plist_is "$app/Contents/Helpers/OSMatesWorker.app/Contents/Info.plist" LSMinimumSystemVersion "$target"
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
        check_hardened_process "$app/Contents/$program"
        found="$(architectures_of "$app/Contents/$program")"
        [[ "$found" == "$slices" ]] || die "$program's slices are $found, not $slices (ADR-0181)"
    done
}

# One OSMatesCore.framework, in Contents/Frameworks, signed without entitlements, that defines each of its modules; each
# program loads it by its install name through its own rpaths, and nothing else outside the system but Sparkle in the
# app; no program defines one of the framework's modules or a class of one (ADR-0220).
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
            [[ "$found" == "$rpaths" ]] || die "$program's rpaths are ${found:-none}, not $rpaths"
            libraries="$(libraries_of "$app/Contents/$program" "$arch")"
            grep -qxF "$CORE_INSTALL_NAME" <<<"$libraries" || die "$program does not load $CORE_INSTALL_NAME"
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

check_profiles() {
    local app="$1" others
    check_worker_profile "$app"
    check_app_profile "$app"
    others="$(find "$app" -name embedded.provisionprofile \
        ! -path "$app/Contents/Helpers/OSMatesWorker.app/Contents/embedded.provisionprofile" \
        ! -path "$app/Contents/embedded.provisionprofile")"
    [[ -z "$others" ]] || die "$(head -1 <<<"$others") is a provisioning profile outside the worker's and the app's"
}

# Only the app sends reports; the app carrying the module shows that the name survives the build (ADR-0126 point 2).
# `14OSMatesReports` starts the module's mangled and Objective-C class names, which the Info.plist key the app reads,
# OSMatesReportsURL, cannot match.
check_reports_reach() {
    local app="$1" file
    grep -q 14OSMatesReports "$app/Contents/MacOS/OSMates" ||
        die "OSMates does not carry OSMatesReports, so its absence elsewhere proves nothing"
    for file in "$app/Contents/Helpers/osmatesd" "$app/Contents/Helpers/osmates" \
        "$app/Contents/Helpers/osmates-remoted" "$app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker" \
        "$app/$CORE"; do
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
    for file in "$app/Contents/MacOS/OSMates" "$app/Contents/Helpers/osmatesd" "$app/Contents/Helpers/osmates" \
        "$app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker" "$app/$CORE"; do
        if grep -q -e 7NIOCore -e 8NIOHTTP1 -e 12NIOWebSocket -e 20NIOTransportServices "$file"; then
            die "$file links SwiftNIO: only osmates-remoted does (ADR-0150)"
        fi
    done
    # osmatesd's credential authority builds certificates with swift-certificates (ADR-0160).
    for file in "$app/Contents/MacOS/OSMates" "$app/Contents/Helpers/osmates" \
        "$app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker" "$app/$CORE"; do
        if grep -q -e 4X509 -e 9SwiftASN1 -e CCryptoBoringSSL_ "$file"; then
            die "$file links swift-certificates or BoringSSL: only osmates-remoted and osmatesd do (ADR-0151, ADR-0160)"
        fi
    done
    # Debug builds alone read the test defaults that give the helper's dials a second identity (ADR-0151).
    for file in "$helper" "$app/Contents/MacOS/OSMates" "$app/Contents/Helpers/osmatesd" "$app/Contents/Helpers/osmates" \
        "$app/$CORE"; do
        if grep -q OSMATES_REMOTE_TEST_ "$file"; then
            die "$file carries OSMATES_REMOTE_TEST_ defaults, which only a Debug build reads (ADR-0151)"
        fi
    done
}

# Debug builds alone have the Secure Boot and 3D switches for Windows clones (ADR-0193 point 11 and its amendment).
check_debug_switches() {
    local app="$1" file
    for file in "$app/Contents/MacOS/OSMates" "$app/Contents/Helpers/osmatesd" "$app/Contents/Helpers/osmates" \
        "$app/Contents/Helpers/osmates-remoted" "$app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker" \
        "$app/$CORE"; do
        if grep -q -e DeveloperAcceleratedGraphics -e DeveloperSecureBoot "$file"; then
            die "$file carries a Windows clone's switch, which only a Debug build has (ADR-0193)"
        fi
    done
}

# The LaunchAgents of the update's bootstrap as update-bootstrap.json has them, each program signed with the identifier
# osmatesd requires of it, which every later release keeps (ADR-0093 point 4).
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
}

# Sparkle's key, which only a release's build carries, its checks, and its feed, the appcast beside the files on either
# channel (ADR-0083, ADR-0216).
check_sparkle() {
    local info="$1/Contents/Info.plist"
    plist_is "$info" SUPublicEDKey "$SPARKLE_PUBLIC_ED_KEY"
    plist_is "$info" SUFeedURL "${DOWNLOADS}appcast.xml"
    plist_is "$info" SUVerifyUpdateBeforeExtraction true
    plist_is "$info" SURequireSignedFeed true
}

verify_app() {
    local app="$1" info="$1/Contents/Info.plist" resources="$1/Contents/Resources" file
    codesign --verify --deep --strict --verbose=2 "$app"
    while IFS= read -r -d '' file; do
        if file -b "$file" | grep -q '^Mach-O'; then
            check_code "$file"
        fi
    done < <(find "$app/Contents" -type f -perm +111 -print0)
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
    check_profiles "$app"
    check_reports_reach "$app"
    check_remote_reach "$app"
    check_debug_switches "$app"
    check_bootstrap "$app"

    local package="$resources/MacGuestTools/OSMates Agent.pkg" expanded="$OUT/agent-package"
    check_package "$package"
    rm -rf "$expanded"
    pkgutil --expand-full "$package" "$expanded"
    local bundle="$expanded/Payload/Library/Application Support/OSMates/OSMates Agent.app"
    local agent="$bundle/Contents/MacOS/osmates-agent"
    codesign --verify --deep --strict --verbose=2 "$bundle"
    check_code "$bundle"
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
    codesign --sign "$APPLICATION" --timestamp "$DMG"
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

# Homebrew's cask, beside feed/ and not in it, which goes to the tap osmates/homebrew-tap by hand; a beta gets none
# (ADR-0127 point 9).
write_cask() {
    [[ -n "$CHANNEL" ]] || OSMATES_DOWNLOADS="$DOWNLOADS" "$CASK" write "$DMG" "$OUT" >/dev/null
}

# The release's text, its known issues one heading down with their links to guide pages made absolute, then the SBOM
# and the source archives, then the release before on the channel, from the fetched appcast, and the way back to it
# (ADR-0094).
notes() {
    local notes="$OUT/feed/OSMates-$VERSION.md" archive earlier
    earlier="$(appcast earlier "$OUT/feed" ${CHANNEL:+"$CHANNEL"})"
    {
        cat "$ROOT/docs/releases/$VERSION.md"
        printf '\n## Known issues\n\n'
        sed -E -e '1d' -e 's/^## /### /' \
            -e "s@\]\(index\.md(#[^)]*)?\)@](${GUIDES}\1)@g" \
            -e "s@\]\(([a-z0-9-]+)\.md(#[^)]*)?\)@](${GUIDES}/\1\2)@g" \
            "$OUT/known-issues.md" | sed -e '/./,$!d'
        printf '\n## Open-source software\n\n'
        printf -- '- [Software bill of materials](%sOSMates-%s.spdx.json), SPDX 2.3\n' "$DOWNLOADS" "$VERSION"
        for archive in "$OUT/beside"/*-source.tar.gz; do
            [[ -f "$archive" ]] || continue
            printf -- '- [%s](%s%s), the source of what OSMates carries under the GPL\n' "$(basename "$archive")" \
                "$DOWNLOADS" "$(basename "$archive")"
        done
        if [[ -n "$earlier" ]]; then
            printf '\n## Earlier version\n\n'
            printf -- '- [OSMates %s](%sOSMates-%s.dmg), the release before this one\n' "$earlier" "$DOWNLOADS" "$earlier"
            printf -- '- [Go back to an earlier version](%s/snapshots#go-back-to-an-earlier-version)\n' "$GUIDES"
        fi
    } >"$notes"
    grep -qF "]($WINDOWS_AGENT_GUIDE)" "$notes" || die "the notes do not link $WINDOWS_AGENT_GUIDE"
    # Every link has a scheme, as a trial feed's file:// links do.
    local relative
    relative="$(grep -oE '\]\([^)]*\)' "$notes" | grep -vE '^\]\([a-z][a-z0-9+.-]*:' || true)"
    [[ -z "$relative" ]] || die "the notes keep a relative link: $(head -1 <<<"$relative")"
}

main() {
    [[ $# -eq 1 || ($# -eq 2 && "$2" == beta) ]] || {
        echo "usage: $0 <version> [beta]" >&2
        exit 64
    }
    VERSION="$1"
    CHANNEL="${2:-}"
    [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$VERSION is not three integers, such as 0.2.0"
    # Only Sparkle's tools get the private key, and appcast.sh the bucket's, not the build and the build scripts of the
    # agent's dependencies.
    SPARKLE_KEY="${SPARKLE_PRIVATE_KEY:-}"
    unset SPARKLE_PRIVATE_KEY
    R2_ENV=()
    local variable
    for variable in R2_ACCOUNT_ID R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_BUCKET; do
        R2_ENV+=("$variable=${!variable:-}")
        unset "$variable"
    done
    OUT="$ROOT/.build/release/$VERSION"
    DMG="$OUT/OSMates-$VERSION.dmg"
    RELEASE_DATE="$(release_date)"
    rm -rf "$OUT"
    mkdir -p "$OUT"
    preflight
    archive
    verify_app "$OUT/export/OSMates.app"
    make_dmg
    notarize
    verify_dmg
    write_cask
    OSMATES_DOWNLOADS="$DOWNLOADS" "$ROOT/scripts/build/sbom.sh" write "$DMG" "$OUT/beside"
    notes
    SPARKLE_PRIVATE_KEY="$SPARKLE_KEY" OSMATES_DOWNLOADS="$DOWNLOADS" OSMATES_RELEASE_DATE="$RELEASE_DATE" \
        appcast write "$DMG" "$OUT/feed" ${CHANNEL:+"$CHANNEL"}
    # Only now: generate_appcast takes any .tar.gz in its folder for an update.
    cp "$OUT/beside"/* "$OUT/feed/"
    echo "OSMates $VERSION is in $OUT; make publish uploads feed/. Its known issues are" \
        "$DOCS_REPOSITORY@$(jq -r .commit "$OUT/docs.json"), which its tag's message names."
    if [[ -n "$CHANNEL" ]]; then
        echo "A beta has no Homebrew cask."
    else
        echo "$OUT/osmates.rb is its Homebrew cask: after make publish, commit it to osmates/homebrew-tap by hand," \
            "as docs/development/releasing.md says."
    fi
}

# Sourced, it only defines the steps, for trying one of them.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
