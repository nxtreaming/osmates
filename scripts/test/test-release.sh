#!/usr/bin/env bash
set -euo pipefail

# Nothing is built, signed, uploaded or tagged: scripts/test/fakes/gh and scripts/test/fakes/curl stand in for GitHub
# (ADR-0083, ADR-0230).

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPTS/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export PATH="$SCRIPTS/fakes:$PATH"
unset OSMATES_DOWNLOADS OSMATES_DOCS OSMATES_DOCS_COMMIT OSMATES_BUILD_LOG DSYM_RECIPIENT FAKE_GH FAKE_CURL_FILES
RELEASES=https://github.com/osmates/osmates/releases/download
DOWNLOADS=$RELEASES/v0.3.0-beta.1/
FEED=https://downloads.osmates.com/appcast.xml
# Another https place, which a release's tag rules out.
ELSEWHERE=https://files.example.test/osmates/
failures=0

fail() {
    echo "FAIL: $*"
    failures=$((failures + 1))
}

# step <downloads> <channel> <step...>: one of release.sh's steps, sourced with those values.
step() {
    local downloads="$1" channel="$2"
    shift 2
    (
        export OSMATES_DOWNLOADS="$downloads"
        # shellcheck source=release.sh
        source "$SCRIPTS/../release/release.sh"
        CHANNEL="$channel"
        "$@"
    )
}

# takes|refuses <part of the error or nothing> <downloads> <channel> <step...>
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

# Every build's SUFeedURL is the one feed, whatever the release (ADR-0216).
[[ "$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$ROOT/OSMates/Info.plist")" == "$FEED" ]] ||
    fail "Info.plist's SUFeedURL is not $FEED"
[[ "$(sed -n 's/^FEED=//p' "$SCRIPTS/../release/github.sh")" == "$FEED" ]] || fail "github.sh's feed is not $FEED"

# A tag is v<version> or v<version>-beta.<n>, and before 1.0.0 only a beta's.
tagged() {
    check_tag_channel "$1"
    [[ "$VERSION|$CHANNEL" == "$2" ]] || die "$1 is $VERSION|$CHANNEL"
}
takes "" "" tagged v0.3.0-beta.1 "0.3.0|beta"
takes "" "" tagged v0.10.2-beta.12 "0.10.2|beta"
takes "" "" tagged v1.0.0 "1.0.0|"
takes "" "" tagged v1.2.0-beta.3 "1.2.0|beta"
refuses "v0.3.0 is a release of the default channel before 1.0.0" "" "" tagged v0.3.0 x
for tag in 0.3.0 v0.3 v0.3.0-beta v0.3.0-beta.0 v0.3.0-rc.1 v01.0.0 v1.0.0-beta.1x "v1.0.0 "; do
    refuses "is not a release's tag" "" "" tagged "$tag" x
done

# The files are in the tag's GitHub release, and every build's SUFeedURL is the one feed, before anything is built.
addressed() {
    TAG=v0.3.0-beta.1
    DRY_RUN="${1:-}"
    check_addresses
}
takes "$DOWNLOADS" beta addressed
refuses "a release names its files in its GitHub release, $DOWNLOADS, not $ELSEWHERE" "$ELSEWHERE" beta addressed
takes "$ELSEWHERE" beta addressed dry
takes "file:///tmp/osmates-trial/" beta addressed dry
for downloads in "" "$RELEASES/v0.3.0-beta.1" "http://downloads.osmates.com/" "$RELEASES/v0.3.0-beta.1/?x=/"; do
    refuses "set OSMATES_DOWNLOADS" "$downloads" beta addressed
done
mkdir -p "$WORK/elsewhere/OSMates"
cp "$ROOT/OSMates/Info.plist" "$WORK/elsewhere/OSMates/"
/usr/libexec/PlistBuddy -c "Set :SUFeedURL https://osmates.com/beta/appcast.xml" "$WORK/elsewhere/OSMates/Info.plist"
fed_elsewhere() {
    ROOT="$WORK/elsewhere"
    addressed
}
refuses "SUFeedURL is 'https://osmates.com/beta/appcast.xml', not every build's feed, $FEED" "$DOWNLOADS" beta \
    fed_elsewhere

# check_sparkle reads the app's SUFeedURL, the one feed on either channel.
app="$WORK/OSMates.app"
mkdir -p "$app/Contents"
key="$(sed -n 's/^SPARKLE_PUBLIC_ED_KEY=//p' "$SCRIPTS/../release/release.sh")"
for setting in "SUPublicEDKey string $key" "SUFeedURL string $FEED" \
    "SUVerifyUpdateBeforeExtraction bool true" "SURequireSignedFeed bool true"; do
    read -r name type value <<<"$setting"
    /usr/libexec/PlistBuddy -c "Add :$name $type $value" "$app/Contents/Info.plist" >/dev/null
done
takes "$DOWNLOADS" "" check_sparkle "$app"
takes "$DOWNLOADS" beta check_sparkle "$app"
/usr/libexec/PlistBuddy -c "Set :SUFeedURL https://osmates.com/beta/appcast.xml" "$app/Contents/Info.plist"
refuses "SUFeedURL is 'https://osmates.com/beta/appcast.xml', not '$FEED'" "$DOWNLOADS" beta check_sparkle "$app"

# check_app_intents reads the metadata Xcode writes into the app (ADR-0180).
intents="$WORK/Intents.app/Contents/Resources/Metadata.appintents/extract.actionsdata"
mkdir -p "$(dirname "$intents")"
cat > "$intents" << 'JSON'
{"actions": {"StartMachineIntent": {}, "ShutDownMachineIntent": {}, "ForceStopMachineIntent": {},
 "SuspendMachineIntent": {}, "TakeSnapshotIntent": {}}, "entities": {"MachineEntity": {}},
 "autoShortcuts": [{"actionIdentifier": "StartMachineIntent"}, {"actionIdentifier": "ShutDownMachineIntent"},
 {"actionIdentifier": "SuspendMachineIntent"}, {"actionIdentifier": "TakeSnapshotIntent"}]}
JSON
takes "" "" check_app_intents "$WORK/Intents.app"
jq '.autoShortcuts[2].actionIdentifier = "ShutDownMachineIntent"' "$intents" > "$WORK/repeated.json"
cp "$intents" "$WORK/whole.json"
mv "$WORK/repeated.json" "$intents"
refuses "not four on four intent types" "" "" check_app_intents "$WORK/Intents.app"
jq 'del(.actions.SuspendMachineIntent)' "$WORK/whole.json" > "$intents"
refuses "lacks SuspendMachineIntent" "" "" check_app_intents "$WORK/Intents.app"
rm "$intents"
refuses "has no App Intents metadata" "" "" check_app_intents "$WORK/Intents.app"

# Xcode signs each program with its target's entitlements file, which carries Enhanced Security's as the release checks
# them (ADR-0181).
committed_of() {
    entitlements_of() { plutil -convert json -o - "$1"; }
    architectures_of() { echo arm64; }
    check_hardened_process "$ROOT/$1"
}
for file in OSMates/OSMates.entitlements OSMates/OSMatesOfficial.entitlements OSMatesDaemon/OSMatesDaemon.entitlements \
    OSMatesCLI/OSMatesCLI.entitlements OSMatesRemoteHelper/OSMatesRemoteHelper.entitlements \
    OSMatesWorker/OSMatesWorker.entitlements OSMatesAppLauncher/OSMatesAppLauncher.entitlements; do
    takes "" "" committed_of "$file"
done
# The app's file is a setting's, OSMates/OSMates.entitlements but in the official app's archive (ADR-0212).
for file in '"$(OSMATES_APP_ENTITLEMENTS)"' OSMatesDaemon/OSMatesDaemon.entitlements \
    OSMatesCLI/OSMatesCLI.entitlements OSMatesRemoteHelper/OSMatesRemoteHelper.entitlements \
    OSMatesWorker/OSMatesWorker.entitlements OSMatesAppLauncher/OSMatesAppLauncher.entitlements; do
    [[ "$(grep -cF "CODE_SIGN_ENTITLEMENTS = $file;" "$ROOT/OSMates.xcodeproj/project.pbxproj")" == 2 ]] ||
        fail "the project does not sign its Debug and Release builds with $file"
done
grep -qx 'OSMATES_APP_ENTITLEMENTS = OSMates/OSMates.entitlements' "$ROOT/Configs/Shared.xcconfig" ||
    fail "Shared.xcconfig does not give OSMATES_APP_ENTITLEMENTS OSMates/OSMates.entitlements"

# The launcher template claims Enhanced Security's alone and names the team it is built for (ADR-0249).
security_value() {
    printf '%s' "$ENHANCED_SECURITY"
}
[[ "$(plutil -convert json -o - "$ROOT/OSMatesAppLauncher/OSMatesAppLauncher.entitlements" | jq -cS .)" == \
    "$(step "" "" security_value | jq -cS .)" ]] ||
    fail "OSMatesAppLauncher/OSMatesAppLauncher.entitlements is not Enhanced Security's alone"
launcher_team="$(/usr/libexec/PlistBuddy -c 'Print :OSMatesTeam' "$ROOT/OSMatesAppLauncher/Info.plist")"
[[ "$launcher_team" == '$(DEVELOPMENT_TEAM)' ]] ||
    fail "OSMatesAppLauncher/Info.plist's OSMatesTeam is $launcher_team, not \$(DEVELOPMENT_TEAM)"

# check_enhanced_security reads each program's slices and their entitlements, here from $WORK/secure: <role>.archs and
# <role>.json, which a program without entitlements lacks. The roles keep apart names that differ in case alone.
security_of() {
    role() {
        case "$1" in
        */MacOS/OSMates) echo app ;;
        */osmatesd) echo daemon ;;
        */osmates) echo cli ;;
        */osmates-remoted) echo remote ;;
        */OSMatesWorker) echo worker ;;
        */OSMates\ App) echo launcher ;;
        esac
    }
    entitlements_of() { cat "$WORK/secure/$(role "$1").json" 2>/dev/null; }
    architectures_of() { cat "$WORK/secure/$(role "$1").archs"; }
    check_enhanced_security "$WORK/Secure.app"
}
secured() {
    local extra="${2:-}"
    [[ -n "$extra" ]] || extra='{}'
    jq --argjson want "$(step "" "" security_value)" '$want + .' <<<"$extra" >"$WORK/secure/$1.json"
}
mkdir -p "$WORK/secure"
for role in app daemon cli remote worker launcher; do
    secured "$role"
done
secured worker '{"com.apple.security.hypervisor": true}'
# The helpers ship arm64e alone; the app and the worker arm64, as Sparkle and the renderer's libraries are, and the
# launcher template arm64 as its target builds it.
for role in daemon cli remote; do
    echo arm64e >"$WORK/secure/$role.archs"
done
for role in app worker launcher; do
    echo arm64 >"$WORK/secure/$role.archs"
done
takes "" "" security_of
echo "arm64 arm64e" >"$WORK/secure/cli.archs"
refuses "Helpers/osmates's slices are arm64 arm64e, not arm64e" "" "" security_of
echo arm64 >"$WORK/secure/cli.archs"
refuses "Helpers/osmates's slices are arm64, not arm64e" "" "" security_of
echo arm64e >"$WORK/secure/cli.archs"
echo "arm64 arm64e" >"$WORK/secure/worker.archs"
refuses "OSMatesWorker's slices are arm64 arm64e, not arm64" "" "" security_of
echo arm64 >"$WORK/secure/worker.archs"
echo arm64e >"$WORK/secure/app.archs"
refuses "MacOS/OSMates's slices are arm64e, not arm64" "" "" security_of
echo arm64 >"$WORK/secure/app.archs"
echo "arm64 arm64e" >"$WORK/secure/launcher.archs"
refuses "Helpers/OSMates App.app/Contents/MacOS/OSMates App's slices are arm64 arm64e, not arm64" "" "" security_of
echo arm64 >"$WORK/secure/launcher.archs"
secured daemon
jq 'del(.["com.apple.security.hardened-process.checked-allocations.soft-mode"])' "$WORK/secure/daemon.json" \
    >"$WORK/secure/daemon.edited"
mv "$WORK/secure/daemon.edited" "$WORK/secure/daemon.json"
refuses "does not have Enhanced Security's com.apple.security.hardened-process.checked-allocations.soft-mode" \
    "" "" security_of
secured daemon
secured worker '{"com.apple.security.hardened-process.no-guard-objects": true}'
refuses "does not have Enhanced Security's com.apple.security.hardened-process.no-guard-objects" "" "" security_of
secured worker
secured remote '{"com.apple.security.hardened-process.enhanced-security-version-string": 2}'
refuses "enhanced-security-version-string" "" "" security_of
secured remote
rm "$WORK/secure/app.json"
refuses "MacOS/OSMates's arm64 slice has no entitlements" "" "" security_of
secured app
rm "$WORK/secure/launcher.json"
refuses "OSMates App.app/Contents/MacOS/OSMates App's arm64 slice has no entitlements" "" "" security_of
secured launcher
rm "$WORK/secure/remote.archs"
refuses "osmates-remoted is not a program lipo reads" "" "" security_of

# check_shared_framework reads a bundle in $WORK/Shared.app, whose framework is folders and links, each slice's load
# commands from $WORK/shared/<role>.<arch>.<install|libraries|rpaths|json>, each program's classes from
# $WORK/shared/<role>.classes and each image's strings from $WORK/shared/<role>.strings.
shared_of() {
    role() {
        case "$1" in
        */MacOS/OSMates) echo app ;;
        */osmatesd) echo daemon ;;
        */osmates) echo cli ;;
        */osmates-remoted) echo remote ;;
        */OSMatesWorker) echo worker ;;
        */OSMates\ App) echo launcher ;;
        */Versions/A/OSMatesCore) echo core ;;
        esac
    }
    architectures_of() { cat "$WORK/shared/$(role "$1").archs"; }
    install_name_of() { cat "$WORK/shared/$(role "$1").$2.install"; }
    libraries_of() { cat "$WORK/shared/$(role "$1").$2.libraries"; }
    rpaths_of() { cat "$WORK/shared/$(role "$1").$2.rpaths"; }
    classes_of() { cat "$WORK/shared/$(role "$1").classes"; }
    strings_of() { cat "$WORK/shared/$(role "$1").strings"; }
    entitlements_of() { cat "$WORK/shared/$(role "$1").$2.json" 2>/dev/null; }
    check_shared_framework "$WORK/Shared.app"
}
# program <role> <slices> <rpath>...: a program that loads the framework and the system's libraries alone.
program() {
    local role="$1" slices="$2" arch
    shift 2
    echo "$slices" >"$WORK/shared/$role.archs"
    for arch in $slices; do
        printf '%s\n' @rpath/OSMatesCore.framework/Versions/A/OSMatesCore /usr/lib/libSystem.B.dylib \
            /System/Library/Frameworks/Foundation.framework/Versions/C/Foundation >"$WORK/shared/$role.$arch.libraries"
        printf '%s\n' "$@" >"$WORK/shared/$role.$arch.rpaths"
    done
    printf '_TtC%s%s7Program\n_TtCs12_SwiftObject\n' "${#role}" "$role" >"$WORK/shared/$role.classes"
    printf '%s\n' "$role" "$role/main.swift" 13OSMatesDomain7MachineV >"$WORK/shared/$role.strings"
}
# The launcher template, a program that loads the system's libraries alone, with no rpath.
launcher() {
    program launcher arm64
    sed -i '' '/OSMatesCore/d' "$WORK/shared/launcher.arm64.libraries"
}
core_modules_of() {
    printf '%s\n' "${CORE_MODULES[@]}"
}
# release.sh names the framework's Swift modules: OSMatesCore's targets but CMuslCrypt, which is C.
manifest_modules="$(perl -0777 -ne 'print "$1\n" while /\.target\(\s*name: "(\w+)"/g' \
    "$ROOT/Packages/OSMatesCore/Package.swift" | grep -vx CMuslCrypt | sort)"
[[ "$(step "" "" core_modules_of | sort)" == "$manifest_modules" ]] ||
    fail "release.sh's CORE_MODULES are not OSMatesCore's Swift targets: $(tr '\n' ' ' <<<"$manifest_modules")"
core="$WORK/Shared.app/Contents/Frameworks/OSMatesCore.framework"
mkdir -p "$WORK/shared" "$core/Versions/A/Resources" "$WORK/Shared.app/Contents/MacOS" \
    "$WORK/Shared.app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS" \
    "$WORK/Shared.app/Contents/Helpers/OSMates App.app/Contents/MacOS"
echo binary >"$core/Versions/A/OSMatesCore"
ln -s A "$core/Versions/Current"
ln -s Versions/Current/OSMatesCore "$core/OSMatesCore"
ln -s Versions/Current/Resources "$core/Resources"
echo "arm64 arm64e" >"$WORK/shared/core.archs"
for arch in arm64 arm64e; do
    echo @rpath/OSMatesCore.framework/Versions/A/OSMatesCore >"$WORK/shared/core.$arch.install"
done
printf '%s\n' "$manifest_modules" OSMatesDomain/Machine.swift >"$WORK/shared/core.strings"
program app arm64 @executable_path/../Frameworks
echo @rpath/Sparkle.framework/Versions/B/Sparkle >>"$WORK/shared/app.arm64.libraries"
for role in daemon cli remote; do
    program "$role" arm64e @executable_path/../Frameworks
done
program worker arm64 @executable_path/../Frameworks @executable_path/../../../../Frameworks
launcher
takes "" "" shared_of
mkdir -p "$WORK/Shared.app/Contents/Helpers/OSMatesWorker.app/Contents/Frameworks"
cp -R "$core" "$WORK/Shared.app/Contents/Helpers/OSMatesWorker.app/Contents/Frameworks/"
refuses "OSMatesWorker.app/Contents/Frameworks/OSMatesCore.framework, not once in Contents/Frameworks" "" "" shared_of
rm -r "$WORK/Shared.app/Contents/Helpers/OSMatesWorker.app/Contents/Frameworks"
mv "$core" "$WORK/core"
refuses "the app has OSMatesCore.framework at no place, not once in Contents/Frameworks" "" "" shared_of
mv "$WORK/core" "$core"
rm "$core/Versions/Current"
refuses "OSMatesCore.framework is not a versioned framework" "" "" shared_of
ln -s A "$core/Versions/Current"
echo arm64 >"$WORK/shared/core.archs"
refuses "OSMatesCore.framework's slices are arm64, not arm64 arm64e" "" "" shared_of
echo "arm64 arm64e" >"$WORK/shared/core.archs"
echo /Library/Frameworks/OSMatesCore.framework/Versions/A/OSMatesCore >"$WORK/shared/core.arm64e.install"
refuses "OSMatesCore.framework's arm64e install name is /Library/Frameworks/" "" "" shared_of
echo @rpath/OSMatesCore.framework/Versions/A/OSMatesCore >"$WORK/shared/core.arm64e.install"
echo '{"com.apple.security.hardened-process": true}' >"$WORK/shared/core.arm64.json"
refuses "OSMatesCore.framework's arm64 slice has entitlements" "" "" shared_of
rm "$WORK/shared/core.arm64.json"
# The rpaths Xcode adds in a Debug build, or none of the bundle's.
program worker arm64 @executable_path/../Frameworks
refuses "OSMatesWorker's rpaths are @executable_path/../Frameworks, not" "" "" shared_of
program worker arm64 @executable_path/../Frameworks @executable_path/../../../../Frameworks
program daemon arm64e @executable_path/../Frameworks /Users/jane/OSMates/.build/xcode/Build/Products/Debug/PackageFrameworks
refuses "Helpers/osmatesd's rpaths are @executable_path/../Frameworks /Users/jane/" "" "" shared_of
program daemon arm64e
refuses "Helpers/osmatesd's rpaths are none, not @executable_path/../Frameworks" "" "" shared_of
program daemon arm64e @executable_path/../Frameworks
sed -i '' '/OSMatesCore/d' "$WORK/shared/cli.arm64e.libraries"
refuses "Helpers/osmates does not load @rpath/OSMatesCore.framework" "" "" shared_of
program cli arm64e @executable_path/../Frameworks
echo @rpath/Sparkle.framework/Versions/B/Sparkle >>"$WORK/shared/remote.arm64e.libraries"
refuses "Helpers/osmates-remoted loads @rpath/Sparkle.framework/Versions/B/Sparkle, outside the system" "" "" shared_of
program remote arm64e @executable_path/../Frameworks
echo /opt/homebrew/lib/libssl.3.dylib >>"$WORK/shared/app.arm64.libraries"
refuses "MacOS/OSMates loads /opt/homebrew/lib/libssl.3.dylib" "" "" shared_of
program app arm64 @executable_path/../Frameworks
echo @rpath/Sparkle.framework/Versions/B/Sparkle >>"$WORK/shared/app.arm64.libraries"
# A class of a module outside the framework is the program's own.
echo _TtC13OSMatesImages10Downloader >>"$WORK/shared/daemon.classes"
takes "" "" shared_of
for class in _TtC13OSMatesDomain7Machine _TtCC10OSMatesMCP9MCPServer7Session _TtCV18OSMatesApplication3Job4Box; do
    program worker arm64 @executable_path/../Frameworks @executable_path/../../../../Frameworks
    echo "$class" >>"$WORK/shared/worker.classes"
    refuses "OSMatesWorker defines classes of" "" "" shared_of
done
program worker arm64 @executable_path/../Frameworks @executable_path/../../../../Frameworks
: >"$WORK/shared/cli.classes"
refuses "dyld_info lists no class of Helpers/osmates" "" "" shared_of
program cli arm64e @executable_path/../Frameworks
takes "" "" shared_of
# Each module the framework defines names itself in a string; a program that defines one too has its string.
grep -vx OSMatesContracts "$WORK/shared/core.strings" >"$WORK/shared/core.edited"
mv "$WORK/shared/core.strings" "$WORK/shared/core.kept"
mv "$WORK/shared/core.edited" "$WORK/shared/core.strings"
refuses "OSMatesCore.framework does not name its module OSMatesContracts" "" "" shared_of
mv "$WORK/shared/core.kept" "$WORK/shared/core.strings"
for module in OSMatesVision OSMatesContracts OSMatesDomain; do
    program remote arm64e @executable_path/../Frameworks
    echo "$module" >>"$WORK/shared/remote.strings"
    refuses "Helpers/osmates-remoted defines the module $module" "" "" shared_of
done
program remote arm64e @executable_path/../Frameworks
takes "" "" shared_of
# Its copies run outside the app, where no rpath finds the framework, so the template loads none (ADR-0249).
launcher_program="Helpers/OSMates App.app/Contents/MacOS/OSMates App"
program launcher arm64
refuses "$launcher_program loads @rpath/OSMatesCore.framework/Versions/A/OSMatesCore, which no rpath" "" "" shared_of
program launcher arm64 @executable_path/../Frameworks
refuses "$launcher_program's rpaths are @executable_path/../Frameworks, not none" "" "" shared_of
launcher
echo @rpath/Sparkle.framework/Versions/B/Sparkle >>"$WORK/shared/launcher.arm64.libraries"
refuses "$launcher_program loads @rpath/Sparkle.framework/Versions/B/Sparkle, outside the system" "" "" shared_of
launcher
echo OSMatesDomain >>"$WORK/shared/launcher.strings"
refuses "$launcher_program defines the module OSMatesDomain" "" "" shared_of
launcher
echo _TtC13OSMatesDomain7Machine >>"$WORK/shared/launcher.classes"
refuses "$launcher_program defines classes of OSMatesDomain" "" "" shared_of
launcher
takes "" "" shared_of

# check_minimum_macos reads the app's plist and each helper app's against the deployment target, and each program's
# minimums, slices and loads, here from $WORK/minimum: <program>.minos, <program>.archs and <program>.loads (ADR-0221).
floor="$(sed -n 's/^MACOSX_DEPLOYMENT_TARGET *= *//p' "$ROOT/Configs/Shared.xcconfig")"
minimum="$WORK/Minimum.app"
minimum_of() {
    host_programs_of() {
        printf '%s\n' "$1/Contents/Helpers/osmatesd" "$1/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker" \
            "$1/Contents/Helpers/OSMates App.app/Contents/MacOS/OSMates App" \
            "$1/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
    }
    minimums_of() { cat "$WORK/minimum/$(basename "$1").minos"; }
    loads_of() { cat "$WORK/minimum/$(basename "$1").loads"; }
    architectures_of() { cat "$WORK/minimum/$(basename "$1").archs"; }
    check_minimum_macos "$minimum"
}
floor_in() {
    for plist in "$minimum/Contents/Info.plist" "$minimum/Contents/Helpers/OSMatesWorker.app/Contents/Info.plist" \
        "$minimum/Contents/Helpers/OSMates App.app/Contents/Info.plist"; do
        mkdir -p "$(dirname "$plist")"
        plutil -create xml1 "$plist"
        plutil -insert LSMinimumSystemVersion -string "$1" "$plist"
    done
}
weak="/System/Library/Frameworks/AccessoryAccess.framework/Versions/A/AccessoryAccess"
disk_images="/System/Library/Frameworks/DiskImageKit.framework/Versions/A/DiskImageKit"
mkdir -p "$WORK/minimum"
floor_in "$floor"
printf '%s\n' "$floor" "$floor" >"$WORK/minimum/osmatesd.minos"
echo 12.0 >"$WORK/minimum/OSMatesWorker.minos"
echo "arm64 arm64e" >"$WORK/minimum/osmatesd.archs"
echo arm64 >"$WORK/minimum/OSMatesWorker.archs"
echo 12.0 >"$WORK/minimum/Sparkle.minos"
echo "x86_64 arm64" >"$WORK/minimum/Sparkle.archs"
echo "LC_LOAD_DYLIB /usr/lib/libSystem.B.dylib" >"$WORK/minimum/Sparkle.loads"
echo "LC_LOAD_DYLIB /usr/lib/libSystem.B.dylib" >"$WORK/minimum/osmatesd.loads"
printf 'LC_LOAD_WEAK_DYLIB %s\nLC_LOAD_WEAK_DYLIB %s\n' "$weak" "$disk_images" >"$WORK/minimum/OSMatesWorker.loads"
echo "$floor" >"$WORK/minimum/OSMates App.minos"
echo arm64 >"$WORK/minimum/OSMates App.archs"
echo "LC_LOAD_DYLIB /usr/lib/libSystem.B.dylib" >"$WORK/minimum/OSMates App.loads"
takes "" "" minimum_of
printf '%s\n' "$floor" 27.0 >"$WORK/minimum/osmatesd.minos"
refuses "Contents/Helpers/osmatesd needs macOS 27.0, a later macOS than the floor, $floor" "" "" minimum_of
printf '%s\n' "$floor" "$floor" >"$WORK/minimum/osmatesd.minos"
echo "x86_64 arm64" >"$WORK/minimum/OSMatesWorker.archs"
refuses "OSMatesWorker has an x86_64 slice" "" "" minimum_of
echo arm64 >"$WORK/minimum/OSMatesWorker.archs"
printf 'LC_LOAD_DYLIB %s\n' "$weak" >"$WORK/minimum/OSMatesWorker.loads"
refuses "OSMatesWorker loads $weak with LC_LOAD_DYLIB" "" "" minimum_of
printf 'LC_LOAD_DYLIB %s\n' "$disk_images" >"$WORK/minimum/OSMatesWorker.loads"
refuses "OSMatesWorker loads $disk_images with LC_LOAD_DYLIB" "" "" minimum_of
echo "LC_LOAD_DYLIB /usr/lib/libSystem.B.dylib" >"$WORK/minimum/OSMatesWorker.loads"
plutil -replace LSMinimumSystemVersion -string 27.0 "$minimum/Contents/Helpers/OSMatesWorker.app/Contents/Info.plist"
refuses "LSMinimumSystemVersion is '27.0', not '$floor'" "" "" minimum_of
floor_in "$floor"
takes "" "" minimum_of
plutil -replace LSMinimumSystemVersion -string 27.0 "$minimum/Contents/Helpers/OSMates App.app/Contents/Info.plist"
refuses "OSMates App.app/Contents/Info.plist's LSMinimumSystemVersion is '27.0', not '$floor'" "" "" minimum_of
plutil -remove LSMinimumSystemVersion "$minimum/Contents/Helpers/OSMates App.app/Contents/Info.plist"
refuses "OSMates App.app/Contents/Info.plist has no LSMinimumSystemVersion" "" "" minimum_of
floor_in "$floor"
echo 27.0 >"$WORK/minimum/OSMates App.minos"
refuses "Contents/Helpers/OSMates App.app/Contents/MacOS/OSMates App needs macOS 27.0" "" "" minimum_of
echo "$floor" >"$WORK/minimum/OSMates App.minos"
echo "x86_64 arm64" >"$WORK/minimum/OSMates App.archs"
refuses "OSMates App has an x86_64 slice" "" "" minimum_of
echo arm64 >"$WORK/minimum/OSMates App.archs"
takes "" "" minimum_of
for later in "26.10 26.4" "27 26.4" "26.4.1 26.4"; do
    # shellcheck disable=SC2086
    takes "" "" version_later $later
done
for earlier in "26.4 26.4" "26.3.1 26.4" "26.4.0 26.4" "15.7 26.4"; do
    # shellcheck disable=SC2086
    refuses "" "" "" version_later $earlier
done

# Only the app's and the worker's configurations name a profile, by settings only a release's archive sets.
worker_profile="$(sed -n 's/^WORKER_PROFILE="\(.*\)"$/\1/p' "$SCRIPTS/../release/release.sh")"
[[ "$worker_profile" == "OSMates Worker Developer ID" ]] || fail "release.sh names the worker's profile $worker_profile"
app_profile="$(sed -n 's/^APP_PROFILE="\(.*\)"$/\1/p' "$SCRIPTS/../release/release.sh")"
[[ "$app_profile" == "OSMates Developer ID" ]] || fail "release.sh names the app's profile $app_profile"
[[ "$(awk '/buildSettings = \{/ { block = "" } { block = block $0 "\n" } /name = (Debug|Release);/ {
    if (block ~ /PROVISIONING_PROFILE_SPECIFIER/) {
        if (block ~ /PRODUCT_BUNDLE_IDENTIFIER = com\.osmates\.OSMates\.Worker;/ &&
            block ~ /PROVISIONING_PROFILE_SPECIFIER = "\$\(OSMATES_WORKER_PROFILE\)";/) print "worker"
        else if (block ~ /PRODUCT_BUNDLE_IDENTIFIER = com\.osmates\.OSMates;/ &&
            block ~ /PROVISIONING_PROFILE_SPECIFIER = "\$\(OSMATES_APP_PROFILE\)";/) print "app"
        else print "other"
    }
}' "$ROOT/OSMates.xcodeproj/project.pbxproj" | tr '\n' ' ')" == "app app worker worker " ]] ||
    fail "the project does not give the app's two configurations alone \$(OSMATES_APP_PROFILE) and the worker's" \
        "alone \$(OSMATES_WORKER_PROFILE)"
grep -q '^OSMATES_WORKER_PROFILE =$' "$ROOT/Configs/Shared.xcconfig" ||
    fail "Shared.xcconfig does not leave OSMATES_WORKER_PROFILE empty"
grep -q '^OSMATES_APP_PROFILE =$' "$ROOT/Configs/Shared.xcconfig" ||
    fail "Shared.xcconfig does not leave OSMATES_APP_PROFILE empty"
grep -q 'OSMATES_WORKER_PROFILE="$WORKER_PROFILE"' "$SCRIPTS/../release/release.sh" ||
    fail "release.sh does not archive with the worker's profile"
[[ "$(plutil -extract provisioningProfiles json -o - "$ROOT/Configs/ExportOptions.plist" | jq -c .)" == \
    "{\"com.osmates.OSMates.Worker\":\"$worker_profile\"}" ]] ||
    fail "ExportOptions.plist does not map the worker alone to $worker_profile"

# The official file must hold the domains release.sh checks in the signature.
official_entitlements="$(sed -n 's/^APP_ENTITLEMENTS=//p' "$SCRIPTS/../release/release.sh")"
app_domains="$(sed -n "s/^APP_DOMAINS='\(.*\)'$/\1/p" "$SCRIPTS/../release/release.sh")"
[[ "$app_domains" == \
    '["webcredentials:account.tablepro.app","applinks:account.tablepro.app","applinks:osmates.com"]' ]] ||
    fail "release.sh names the app's associated domains $app_domains"
[[ "$(plutil -convert json -o - "$ROOT/$official_entitlements" | jq -cS .)" == \
    "$(plutil -convert json -o - "$ROOT/OSMates/OSMates.entitlements" |
        jq -cS --argjson domains "$app_domains" '. + {"com.apple.developer.associated-domains": $domains}')" ]] ||
    fail "$official_entitlements is not OSMates/OSMates.entitlements with the domains $app_domains"

# A release before 1.0.0 without the private package: the channel "" makes it the official app, beta a beta from source.
before_one() {
    VERSION=0.4.0
    PRIVATE_EDITION="$WORK/no-private-package"
}

# check_association reads $WORK/association.json for the site's file, or finds none without it.
associated() {
    before_one
    association() { cat "$WORK/association.json"; }
    check_association
}
takes "" beta associated
refuses "osmates.com serves no https://osmates.com/.well-known/apple-app-site-association" "" "" associated
echo '{"applinks":{"details":[{"appIDs":["D7HJ5TFYCU.com.osmates.OSMates"],"components":[{"/":"/approval/apr-????????????"}]}]}}' \
    >"$WORK/association.json"
takes "" "" associated
echo '{"applinks":{"details":[{"appIDs":["D7HJ5TFYCU.com.TablePro"],"components":[{"/":"/approval/*"}]}]}}' \
    >"$WORK/association.json"
refuses "does not name D7HJ5TFYCU.com.osmates.OSMates for /approval/" "" "" associated
echo '{"applinks":{"details":[{"appIDs":["D7HJ5TFYCU.com.osmates.OSMates"],"components":[{"/":"/oauth/*"}]}]}}' \
    >"$WORK/association.json"
refuses "does not name D7HJ5TFYCU.com.osmates.OSMates for /approval/" "" "" associated
echo '<html>' >"$WORK/association.json"
refuses "does not name D7HJ5TFYCU.com.osmates.OSMates for /approval/" "" "" associated
rm "$WORK/association.json"

# check_pricing <version> reads $WORK/pricing.json for the account service's prices, or gets no answer without it.
priced() {
    VERSION="$1"
    PRIVATE_EDITION="$WORK/no-private-package"
    pricing() { cat "$WORK/pricing.json"; }
    check_pricing
}
edition_features="$ROOT/docs/reference/edition-features.json"
pro_codes="$(jq -c '[.features[] | select(.edition == "pro") | .code]' "$edition_features")"
every_code="$(jq -c '[.features[].code]' "$edition_features")"
# license <plan> <cycle> <codes> [updates_from]: a license as /v2/pricing lists it.
license() {
    jq -nc --arg plan "$1" --arg cycle "$2" --argjson features "$3" --arg from "${4:-}" '{plan: $plan,
        cycle: $cycle, kind: "license", currency: "USD", amount: 4900, features: $features}
        + if $from == "" then {} else {updates_from: $from} end'
}
renewal='{"plan":"starter","cycle":"lifetime","kind":"renewal","currency":"USD","amount":4900,"features":[]}'
prices() {
    jq -nc '{country: "VN", on_sale: false, plans: $ARGS.positional}' --jsonargs "$@" >"$WORK/pricing.json"
}
early_access="$(license starter lifetime "$pro_codes" 1.0.0)"
takes "$DOWNLOADS" beta priced 0.4.0
refuses "https://api.osmates.com/v2/pricing doesn't answer" "" "" priced 0.4.0
prices "$early_access"
takes "" "" priced 0.4.0
takes "" "" priced 1.0.0
takes "$DOWNLOADS" beta priced 1.2.0
prices "$early_access" "$(license team yearly "$every_code")"
takes "" "" priced 0.4.0
prices "$early_access" "$(license team yearly "$pro_codes")"
refuses "Team's license in https://api.osmates.com/v2/pricing leaves out audit_export, shared_images" \
    "" "" priced 0.4.0
prices "$(license starter lifetime "$(jq -c '. - ["watchdog", "test_matrix"]' <<<"$pro_codes")" 1.0.0)"
refuses "Pro's license in https://api.osmates.com/v2/pricing leaves out test_matrix, watchdog" "" "" priced 0.4.0
refuses "Pro's license in https://api.osmates.com/v2/pricing leaves out test_matrix, watchdog" "" "" priced 1.0.0
prices "$renewal" "$(license team yearly "$every_code")"
refuses "sells no Pro license" "" "" priced 0.4.0
refuses "sells no Pro license" "" "" priced 1.0.0
# Before 1.0.0, Pro is early access, whose year waits for a release from 1.0.0 on; from 1.0.0 it starts at purchase.
prices "$(license starter lifetime "$pro_codes")" "$renewal"
refuses "has updates_from '': before 1.0.0 Pro is early access" "" "" priced 0.4.0
takes "" "" priced 1.0.0
for from in 0.9.0 1.0 01.0.0 1.0.0-beta 1000000000.0.0; do
    prices "$(license starter lifetime "$pro_codes" "$from")"
    refuses "has updates_from '$from'" "" "" priced 0.4.0
done
prices "$(license starter lifetime "$pro_codes" 2.0.0)"
takes "" "" priced 0.4.0
echo '<html>' >"$WORK/pricing.json"
refuses "sells no Pro license" "" "" priced 0.4.0
rm "$WORK/pricing.json"

# xcodebuild writes its arguments to <out>/xcodebuild.
archived() {
    before_one
    DRY_RUN="${1:-}"
    OUT="$WORK/archive/${DRY_RUN:+dry-}${CHANNEL:-official}"
    DERIVED="$WORK/derived" APPLICATION=application INSTALLER=installer RELEASE_DATE=2026-11-29T00:00:00Z
    mkdir -p "$OUT"
    xcodebuild() { printf '%s\n' "$@" >>"$OUT/xcodebuild"; }
    ditto() { :; }
    codesign() { echo "codesign $*" >>"$OUT/xcodebuild"; }
    archive
}
mapped() {
    plutil -extract provisioningProfiles json -o - "$WORK/archive/$1/ExportOptions.plist" | jq -cS .
}
takes "" "" archived
for argument in "OSMATES_APP_PROFILE=$app_profile" "OSMATES_APP_ENTITLEMENTS=$official_entitlements" \
    "OSMATES_WORKER_PROFILE=$worker_profile" "$WORK/archive/official/ExportOptions.plist" \
    "EXCLUDED_ARCHS=x86_64 arm64e.x1"; do
    grep -qxF "$argument" "$WORK/archive/official/xcodebuild" || fail "the official app's xcodebuild lacks $argument"
done
[[ "$(mapped official)" == \
    "{\"com.osmates.OSMates\":\"$app_profile\",\"com.osmates.OSMates.Worker\":\"$worker_profile\"}" ]] ||
    fail "the official app's export maps $(mapped official)"
takes "" beta archived
# The packages, and so the shared framework, leave out the arm64e.x1 slice in every archive (ADR-0220).
grep -qxF "EXCLUDED_ARCHS=x86_64 arm64e.x1" "$WORK/archive/beta/xcodebuild" ||
    fail "a beta's xcodebuild lacks EXCLUDED_ARCHS=x86_64 arm64e.x1"
if grep -q '^OSMATES_APP_' "$WORK/archive/beta/xcodebuild"; then
    fail "a beta from source archives with $(grep '^OSMATES_APP_' "$WORK/archive/beta/xcodebuild" | head -1)"
fi
[[ "$(mapped beta)" == "{\"com.osmates.OSMates.Worker\":\"$worker_profile\"}" ]] ||
    fail "a beta from source's export maps $(mapped beta)"
# Every archive resolves packages from Package.resolved alone; a dry run's is unsigned, without an identity or a profile.
for archive in official beta; do
    grep -qxF -- -onlyUsePackageVersionsFromResolvedFile "$WORK/archive/$archive/xcodebuild" ||
        fail "the $archive archive may resolve packages anew"
done
takes "" beta archived dry
grep -qxF CODE_SIGNING_ALLOWED=NO "$WORK/archive/dry-beta/xcodebuild" || fail "a dry run's archive is signed"
grep -qxF "codesign --force --deep --sign - $WORK/archive/dry-beta/export/OSMates.app" \
    "$WORK/archive/dry-beta/xcodebuild" || fail "a dry run's app is not signed ad hoc, which generate_appcast needs"
if grep -qE '^(CODE_SIGN_IDENTITY|OSMATES_INSTALLER_IDENTITY|OSMATES_WORKER_PROFILE|OSMATES_APP_PROFILE)=' \
    "$WORK/archive/dry-beta/xcodebuild" || grep -qx -- -exportArchive "$WORK/archive/dry-beta/xcodebuild"; then
    fail "a dry run's archive names a credential or exports: $(cat "$WORK/archive/dry-beta/xcodebuild")"
fi
grep -qxF -- -onlyUsePackageVersionsFromResolvedFile "$WORK/archive/dry-beta/xcodebuild" ||
    fail "a dry run's archive may resolve packages anew"
# The Makefile's builds too, which CI runs with its own XCODEBUILD_FLAGS.
[[ "$(grep -c '$(XCODEBUILD_PACKAGES) $(XCODEBUILD_FLAGS)' "$ROOT/Makefile")" -ge 4 ]] ||
    fail "a build of the Makefile may resolve packages anew"

# The archive leaves the committed files as they were; what it adds is ignored or its own.
BUILT="$WORK/built"
mkdir -p "$BUILT"
git -C "$BUILT" init -q
echo '{"pins": []}' >"$BUILT/Package.resolved"
git -C "$BUILT" -c user.name=OSMates -c user.email=tests@osmates.invalid -c commit.gpgsign=false add -A
git -C "$BUILT" -c user.name=OSMates -c user.email=tests@osmates.invalid -c commit.gpgsign=false commit -q -m tree
built() {
    ROOT="$BUILT"
    check_built_tree
}
echo "a product" >"$BUILT/product"
takes "" "" built
echo '{"pins": ["another"]}' >"$BUILT/Package.resolved"
refuses "the build changed the tree, which no commit has:  M Package.resolved" "" "" built

# With OSMATES_BUILD_LOG, xcodebuild's output stays in the file, and the log shows its errors alone, a file of the
# private package by its path and line.
logged() {
    OSMATES_BUILD_LOG="$WORK/build.log"
    xcodebuild() {
        echo "CompileSwift normal arm64 /work/Packages/OSMatesEdition/Pro/Sources/OSMatesPro/License.swift"
        echo "/work/Packages/OSMatesEdition/Pro/Sources/OSMatesPro/License.swift:12:5: error: cannot find 'secret' in scope"
        echo "    let key = secret"
        echo "/work/OSMates/App.swift:3:1: error: expected declaration"
        echo "error: the archive failed"
        return 65
    }
    logged_xcodebuild archive
}
rm -f "$WORK/build.log"
shown="$(step "" "" logged 2>&1 >/dev/null || true)"
[[ "$shown" == "Packages/OSMatesEdition/Pro/Sources/OSMatesPro/License.swift:12: error in the private package
/work/OSMates/App.swift:3:1: error: expected declaration
error: the archive failed" ]] || fail "the build log shows $shown"
grep -q "let key = secret" "$WORK/build.log" || fail "the build's own log lost the private package's line"

# Profiles as the developer portal signs them, here with a throwaway key; security cms reads them as it reads the
# portal's.
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$WORK/signer.key" -out "$WORK/signer.pem" -days 1 \
    -subj "/CN=OSMates tests" 2>/dev/null
openssl x509 -in "$WORK/signer.pem" -outform DER -out "$WORK/signer.cer"
SIGNER_SHA1="$(shasum -a 1 "$WORK/signer.cer" | cut -d ' ' -f 1 | tr '[:lower:]' '[:upper:]')"
mkdir -p "$WORK/profiles"
# Enhanced Security's entitlements as the developer portal writes them in a profile of an App ID with the capability.
portal_secure="$(step "" "" security_value | jq -c 'map_values(if type == "string" then "*" else . end)')"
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
    plutil -replace Entitlements -json "$(plutil -extract Entitlements json -o - "$plist" |
        jq -c --argjson secure "$portal_secure" '. + $secure')" "$plist"
    if [[ $# -gt 0 ]]; then
        plutil "$@" "$plist"
    fi
    openssl smime -sign -binary -nodetach -outform DER -in "$plist" -signer "$WORK/signer.pem" \
        -inkey "$WORK/signer.key" -out "$WORK/profiles/$uuid.provisionprofile"
}

# The preflight against $WORK/profiles, with the keychain's Developer ID Application identity that signed the fixtures.
profile_preflight() {
    before_one
    PROFILES="$WORK/profiles"
    APPLICATION="Developer ID Application: OSMates Tests (D7HJ5TFYCU)"
    identity_hashes() {
        if [[ "$1" == "$APPLICATION" ]]; then
            echo "$SIGNER_SHA1"
        fi
    }
    local missing
    missing="$(missing_profiles)"
    [[ -z "$missing" ]] || die "$missing"
}
WORKER_UUID=11111111-1111-4111-8111-111111111111
WORKER_ID=com.osmates.OSMates.Worker
# The worker's cases run as a beta from source, which needs no app profile.
refuses "no profile in $WORK/profiles is named OSMates Worker Developer ID" "" beta profile_preflight
refuses "Profiles page, make a Developer ID profile named OSMates Worker Developer ID for the App ID $WORKER_ID" \
    "" beta profile_preflight
profile "Mac Team Provisioning Profile: com.osmates.OSMates.Worker" 22222222-2222-4222-8222-222222222222 \
    -remove ProvisionsAllDevices
echo "not a profile" >"$WORK/profiles/33333333-3333-4333-8333-333333333333.provisionprofile"
refuses "no profile in $WORK/profiles is named" "" beta profile_preflight
profile "$worker_profile" "$WORKER_UUID"
takes "" beta profile_preflight
profile "$worker_profile" 44444444-4444-4444-8444-444444444444
refuses "2 profiles in $WORK/profiles are named OSMates Worker Developer ID; keep only the current one" "" beta \
    profile_preflight
rm "$WORK/profiles/44444444-4444-4444-8444-444444444444.provisionprofile"
expect_profile() {
    local reason="$1"
    shift
    profile "$worker_profile" "$WORKER_UUID" "$@"
    refuses "$WORKER_UUID.provisionprofile $reason" "" beta profile_preflight
}
expect_profile "is not a Developer ID profile" -remove ProvisionsAllDevices
# entitlements <App ID> [the USB entitlement's value], with Enhanced Security's
entitlements() {
    jq -cn --arg id "$1" --argjson usb "${2:-null}" --argjson secure "$portal_secure" \
        '{"com.apple.application-identifier": $id}
        + if $usb == null then {} else {"com.apple.developer.accessory-access.usb": $usb} end + $secure'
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
expect_profile "lacks com.apple.developer.accessory-access.usb" -replace Entitlements -json \
    "$(entitlements "D7HJ5TFYCU.$WORKER_ID" '"*"')"
expect_profile "lacks com.apple.security.hardened-process com.apple.security.hardened-process.checked-allocations" \
    -replace Entitlements -json "$(jq -cn --arg id "D7HJ5TFYCU.$WORKER_ID" \
        '{"com.apple.application-identifier": $id, "com.apple.developer.accessory-access.usb": true}')"
expect_profile "lacks com.apple.security.hardened-process.enhanced-security-version-string" \
    -replace Entitlements -json "$(entitlements "D7HJ5TFYCU.$WORKER_ID" true |
        jq -c '.["com.apple.security.hardened-process.enhanced-security-version-string"] = "1"')"
expect_profile "lacks the certificate of Developer ID Application: OSMates Tests (D7HJ5TFYCU)" \
    -replace DeveloperCertificates -xml "<array><data>$(printf 'another certificate' | base64)</data></array>"
profile "$worker_profile" "$WORKER_UUID" -replace DeveloperCertificates -xml \
    "<array><data>$(printf 'another certificate' | base64)</data><data>$(base64 -i "$WORK/signer.cer")</data></array>"
takes "" beta profile_preflight
profile "$worker_profile" "$WORKER_UUID"

# The official app needs its own profile too, for the App ID com.osmates.OSMates with its associated domains.
APP_UUID=55555555-5555-4555-8555-555555555555
APP_ID=com.osmates.OSMates
# app_profile_for <App ID> [the associated domains the profile allows, JSON] [Enhanced Security's entitlements]
app_profile_for() {
    profile "$app_profile" "$APP_UUID" -replace Entitlements -json "$(jq -cn --arg id "D7HJ5TFYCU.$1" \
        --argjson domains "${2:-null}" --argjson secure "${3:-$portal_secure}" \
        '{"com.apple.application-identifier": $id}
        + if $domains == null then {} else {"com.apple.developer.associated-domains": $domains} end + $secure')"
}
refuses "the official app's provisioning profile (no profile in $WORK/profiles is named OSMates Developer ID)" \
    "" "" profile_preflight
refuses "make a Developer ID profile named OSMates Developer ID for the App ID $APP_ID, with its Associated Domains" \
    "" "" profile_preflight
app_profile_for "$APP_ID" '"*"'
takes "" "" profile_preflight
app_profile_for "$APP_ID" "$app_domains"
takes "" "" profile_preflight
app_profile_for "$APP_ID" '["applinks:account.tablepro.app"]'
refuses "$APP_UUID.provisionprofile lacks com.apple.developer.associated-domains" "" "" profile_preflight
app_profile_for "$APP_ID"
refuses "$APP_UUID.provisionprofile lacks com.apple.developer.associated-domains" "" "" profile_preflight
app_profile_for "$WORKER_ID" '"*"'
refuses "$APP_UUID.provisionprofile is not for the App ID $APP_ID" "" "" profile_preflight
# The App ID without Enhanced Security, which Xcode refuses for the app's entitlements.
app_profile_for "$APP_ID" '"*"' '{}'
refuses "$APP_UUID.provisionprofile lacks com.apple.security.hardened-process" "" "" profile_preflight
refuses "for the App ID $APP_ID, with its Associated Domains and Enhanced Security capabilities" "" "" \
    profile_preflight
app_profile_for "$APP_ID" '"*"'
takes "" "" profile_preflight

# check_profiles reads each slice's entitlements from $WORK/app.json and $WORK/worker.json.
exported() {
    before_one
    PROFILES="$WORK/profiles"
    entitlements_of() {
        case "$1" in
        */MacOS/OSMates) cat "$WORK/app.json" ;;
        *) cat "$WORK/worker.json" ;;
        esac
    }
    architectures_of() { echo arm64; }
    check_profiles "$WORK/Signed.app"
}
signed_app="$WORK/Signed.app/Contents"
signed_worker="$signed_app/Helpers/OSMatesWorker.app/Contents"
mkdir -p "$signed_app/MacOS" "$signed_worker/MacOS"
echo '{"com.apple.security.hardened-process": true}' >"$WORK/app.json"
echo '{"com.apple.developer.accessory-access.usb": true, "com.apple.security.hypervisor": true}' >"$WORK/worker.json"
refuses "the worker has no embedded.provisionprofile" "" beta exported
cp "$WORK/profiles/$WORKER_UUID.provisionprofile" "$signed_worker/embedded.provisionprofile"
takes "" beta exported
echo '{"com.apple.security.hypervisor": true}' >"$WORK/worker.json"
refuses "the worker's arm64 slice does not claim com.apple.developer.accessory-access.usb" "" beta exported
echo '{"com.apple.developer.accessory-access.usb": true}' >"$WORK/worker.json"
cp "$WORK/profiles/22222222-2222-4222-8222-222222222222.provisionprofile" "$signed_worker/embedded.provisionprofile"
refuses "the worker's embedded.provisionprofile is not the installed OSMates Worker Developer ID" "" beta exported
cp "$WORK/profiles/$WORKER_UUID.provisionprofile" "$signed_worker/embedded.provisionprofile"
mkdir -p "$signed_app/Helpers/Other.app/Contents"
cp "$WORK/profiles/$WORKER_UUID.provisionprofile" "$signed_app/Helpers/Other.app/Contents/embedded.provisionprofile"
refuses "Other.app/Contents/embedded.provisionprofile is a provisioning profile outside the worker's and the app's" \
    "" beta exported
rm -r "$signed_app/Helpers/Other.app"
# osmatesd signs the template's copies ad hoc, which no profile goes with.
signed_launcher="$signed_app/Helpers/OSMates App.app/Contents"
mkdir -p "$signed_launcher"
cp "$WORK/profiles/$WORKER_UUID.provisionprofile" "$signed_launcher/embedded.provisionprofile"
refuses "OSMates App.app/Contents/embedded.provisionprofile is a provisioning profile outside the worker's and the" \
    "" beta exported
rm "$signed_launcher/embedded.provisionprofile"
takes "" beta exported

# A beta from source carries neither the app's profile nor its associated domains; the official app carries both.
cp "$WORK/profiles/$APP_UUID.provisionprofile" "$signed_app/embedded.provisionprofile"
refuses "the app has an embedded.provisionprofile, which only the official app carries" "" beta exported
rm "$signed_app/embedded.provisionprofile"
echo "{\"com.apple.developer.associated-domains\": $app_domains}" >"$WORK/app.json"
refuses "the app's arm64 slice claims com.apple.developer.associated-domains, which only the official app does" \
    "" beta exported
refuses "the official app has no embedded.provisionprofile" "" "" exported
cp "$WORK/profiles/$APP_UUID.provisionprofile" "$signed_app/embedded.provisionprofile"
takes "" "" exported
cp "$WORK/profiles/$WORKER_UUID.provisionprofile" "$signed_app/embedded.provisionprofile"
refuses "the official app's embedded.provisionprofile is not the installed OSMates Developer ID" "" "" exported
cp "$WORK/profiles/$APP_UUID.provisionprofile" "$signed_app/embedded.provisionprofile"
jq -n --argjson domains "$app_domains" '{"com.apple.developer.associated-domains": ($domains | reverse)}' \
    >"$WORK/app.json"
takes "" "" exported
echo '{"com.apple.developer.associated-domains": ["webcredentials:account.tablepro.app"]}' >"$WORK/app.json"
refuses "the official app's arm64 slice claims com.apple.developer.associated-domains [\"webcredentials:" "" "" \
    exported
echo "{\"com.apple.developer.associated-domains\": $(jq -c '. + ["applinks:example.com"]' <<<"$app_domains")}" \
    >"$WORK/app.json"
refuses "the official app's arm64 slice claims com.apple.developer.associated-domains" "" "" exported
echo '{"com.apple.security.hardened-process": true}' >"$WORK/app.json"
refuses "the official app's arm64 slice claims com.apple.developer.associated-domains null" "" "" exported
rm "$WORK/app.json"
refuses "the official app's arm64 slice has no entitlements" "" "" exported
echo "{\"com.apple.developer.associated-domains\": $app_domains}" >"$WORK/app.json"
takes "" "" exported

# check_launcher_template reads the template's Info.plist and each slice's entitlements from $WORK/launcher.json; a dry
# run's build, signed ad hoc without entitlements, has the Info.plist alone to check.
launched() {
    DRY_RUN="${1:-}"
    entitlements_of() { cat "$WORK/launcher.json" 2>/dev/null; }
    architectures_of() { echo arm64; }
    check_launcher_template "$WORK/Launcher.app"
}
launcher_info="$WORK/Launcher.app/Contents/Helpers/OSMates App.app/Contents/Info.plist"
mkdir -p "$(dirname "$launcher_info")"
plutil -create xml1 "$launcher_info"
plutil -insert OSMatesTeam -string D7HJ5TFYCU "$launcher_info"
step "" "" security_value >"$WORK/launcher.json"
takes "" "" launched
step "" "" security_value | jq '. + {"com.apple.developer.accessory-access.usb": true}' >"$WORK/launcher.json"
refuses "the launcher template's arm64 slice claims com.apple.developer.accessory-access.usb beyond" "" "" launched
takes "" "" launched dry
rm "$WORK/launcher.json"
refuses "the launcher template's arm64 slice has no entitlements" "" "" launched
step "" "" security_value >"$WORK/launcher.json"
# A launcher that names no team takes any program for osmatesd and the worker.
for team in '$(DEVELOPMENT_TEAM)' "" ABCDE12345; do
    plutil -replace OSMatesTeam -string "$team" "$launcher_info"
    refuses "OSMatesTeam is '$team', not 'D7HJ5TFYCU'" "" "" launched
    refuses "OSMatesTeam is '$team', not 'D7HJ5TFYCU'" "" "" launched dry
done
plutil -remove OSMatesTeam "$launcher_info"
refuses "OSMates App.app/Contents/Info.plist has no OSMatesTeam" "" "" launched
plutil -insert OSMatesTeam -string D7HJ5TFYCU "$launcher_info"
takes "" "" launched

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
takes "" "" dated

# soak_passed in a checkout at $SOAKED: a committed passing soak of this commit's code made on the major of the SDK the
# release builds with is the one a release needs, whatever the machine that builds runs; one from macOS 26, where no
# Mac is kept, is neither needed nor enough (ADR-0118, ADR-0221).
SOAKED="$WORK/soaked"
mkdir -p "$SOAKED/docs/soak/0.2.0" "$SOAKED/Configs" "$SOAKED/scripts/release" "$SOAKED/scripts/build"
cp "$ROOT/Configs/Shared.xcconfig" "$SOAKED/Configs/"
echo true >"$SOAKED/scripts/release/release.sh"
echo true >"$SOAKED/scripts/build/sbom.sh"
chmod +x "$SOAKED/scripts/build/sbom.sh"
repo "$SOAKED" init -q
repo "$SOAKED" add Configs scripts
repo "$SOAKED" commit -q -m code
soaked_commit="$(repo "$SOAKED" rev-parse HEAD)"
soak_record() {
    jq -n --arg macOS "$1" --arg commit "$soaked_commit" \
        '{macOS: $macOS, result: "passed", partial: false, build: "release", clean: true, commit: $commit}' \
        >"$SOAKED/docs/soak/0.2.0/apple-m4-pro-macos-${1%%.*}.json"
    repo "$SOAKED" add docs/soak
    repo "$SOAKED" commit -q -m "soak on macOS $1"
}
soaked_on() {
    VERSION=0.2.0
    ROOT="$SOAKED"
    SDK="$1"
    sdk_version() { echo "$SDK"; }
    sw_vers() { echo 26.4; }
    soak_passed
}
# What make tag checks: a beta with no committed record needs none and says nothing of the soak; a record it has must
# still vouch for its code (ADR-0118 point 17).
soak_checked() {
    VERSION=0.2.0
    ROOT="$SOAKED"
    sdk_version() { echo 27.1; }
    unsoaked_beta || soak_passed
}
# preflight in a dry run, which lists the record it would refuse, or nothing.
preflighted() {
    DRY_RUN=1
    TAG=v0.2.0-beta.1
    VERSION=0.2.0
    ROOT="$SOAKED"
    OUT="$WORK/preflight"
    check_addresses() { :; }
    check_version() { :; }
    check_edition() { :; }
    check_aggregate_sources() { :; }
    check_association() { :; }
    check_pricing() { :; }
    check_tree() { :; }
    known_issues() { :; }
    appcast() { :; }
    sdk_version() { echo 27.1; }
    DISK_IMAGE=true preflight
    if [[ -z "$1" ]]; then
        [[ ${#REFUSALS[@]} -eq 0 ]] || die "the dry run lists '${REFUSALS[*]}'"
    else
        [[ "${REFUSALS[*]:-}" == *"$1"* ]] || die "the dry run lists '${REFUSALS[*]:-}'"
    fi
}
refuses "docs/soak/0.2.0 has no committed passing soak of this commit's code on macOS 27: run" "" "" soaked_on 27.1
refuses "docs/soak/0.2.0 has no committed passing soak of this commit's code on macOS 27: run" "" "" soak_checked
takes "" "" preflighted "docs/soak/0.2.0 has no committed passing soak of this commit's code on macOS 27"
output="$(step "" beta soak_checked 2>&1)" || fail "a beta without a soak record was refused: $output"
[[ -z "$output" ]] || fail "a beta without a soak record says: $output"
output="$(step "" beta preflighted "" 2>&1)" || fail "a dry run of a beta without a soak record refused it: $output"
[[ "$output" != *soak* ]] || fail "a dry run of a beta without a soak record says: $output"
# The release job's checkout has no file a commit lacks, so make tag counts none either.
echo '{"result": "failed"}' >"$SOAKED/docs/soak/0.2.0/apple-m4-pro-macos-27.json"
takes "" beta soak_checked
rm "$SOAKED/docs/soak/0.2.0/apple-m4-pro-macos-27.json"
soak_record 26.4
refuses "docs/soak/0.2.0 has no committed passing soak of this commit's code on macOS 27: run" "" "" soaked_on 27.1
refuses "docs/soak/0.2.0 has no committed passing soak of this commit's code on macOS 27: run" "" beta soak_checked
soak_record 27.1
takes "" "" soaked_on 27.1
output="$(step "" beta soak_checked 2>&1)" || fail "a beta with its soak record was refused: $output"
[[ -z "$output" ]] || fail "a beta with its soak record says: $output"
repo "$SOAKED" rm -q docs/soak/0.2.0/apple-m4-pro-macos-26.json
repo "$SOAKED" commit -q -m "no record from macOS 26"
takes "" "" soaked_on 27.1
takes "" "" soaked_on 27.0
refuses "on macOS 28: run" "" "" soaked_on 28.0
# The soak never runs the release scripts, so a fix to them needs no new soak; a change to the build's scripts does.
echo "true # fixed" >"$SOAKED/scripts/release/release.sh"
repo "$SOAKED" commit -q -am "fix the release scripts"
takes "" "" soaked_on 27.1
echo "true # changed" >"$SOAKED/scripts/build/sbom.sh"
repo "$SOAKED" commit -q -am "change a build script"
refuses "soaked $soaked_commit, and scripts/build/sbom.sh changed since" "" "" soaked_on 27.1
# A record of other code is worse than none, for a beta too.
refuses "soaked $soaked_commit, and scripts/build/sbom.sh changed since" "" beta soak_checked
takes "" beta preflighted "soaked $soaked_commit, and scripts/build/sbom.sh changed since"

# check_edition <version> in a checkout at $EDITION: the official app, every release but a beta before 1.0.0 without the
# private package, needs the private package at the commit HEAD records.
edition_in() {
    VERSION="$1"
    ROOT="$EDITION"
    PRIVATE_EDITION="$EDITION/Packages/OSMatesEdition/Pro"
    check_edition
}
takes "$DOWNLOADS" beta edition_in 0.4.0
refuses "needs the private package in Packages/OSMatesEdition/Pro" "" "" edition_in 1.0.0
refuses "needs the private package in Packages/OSMatesEdition/Pro" "" "" edition_in 0.4.0
refuses "OSMates 1.2.0 beta is the official app, which needs the private package" "$DOWNLOADS" beta \
    edition_in 1.2.0
echo '// swift-tools-version: 6.2' >"$PRIVATE/Package.swift"
repo "$PRIVATE" add Package.swift
repo "$PRIVATE" commit -q -m private
recorded="$(repo "$PRIVATE" rev-parse HEAD)"
git clone -q "$PRIVATE" "$EDITION/Packages/OSMatesEdition/Pro"
refuses "is not a submodule HEAD records" "" "" edition_in 1.0.0
refuses "is not a submodule HEAD records" "$DOWNLOADS" beta edition_in 1.2.0
refuses "is not a submodule HEAD records" "$DOWNLOADS" beta edition_in 0.4.0
repo "$EDITION" update-index --add --cacheinfo "160000,$recorded,Packages/OSMatesEdition/Pro"
repo "$EDITION" commit -q -m "record the private package"
takes "" "" edition_in 1.0.0
takes "$DOWNLOADS" beta edition_in 1.2.0
takes "$DOWNLOADS" beta edition_in 0.4.0
echo "// changed" >>"$EDITION/Packages/OSMatesEdition/Pro/Package.swift"
refuses "Packages/OSMatesEdition/Pro has changes" "" "" edition_in 1.0.0
refuses "Packages/OSMatesEdition/Pro has changes" "$DOWNLOADS" beta edition_in 1.2.0
refuses "Packages/OSMatesEdition/Pro has changes" "$DOWNLOADS" beta edition_in 0.4.0
repo "$EDITION/Packages/OSMatesEdition/Pro" commit -q -am other
refuses "which HEAD records" "" "" edition_in 1.0.0
refuses "which HEAD records" "$DOWNLOADS" beta edition_in 0.4.0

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
refuses "names no sourceArchive for viofs" "" "" sources_in 1.0.0 "$official"
refuses "names no sourceArchive for viofs" "" "" sources_in 1.0.0 "$from_source"
refuses "names no sourceArchive for viofs" "$DOWNLOADS" beta sources_in 1.2.0 "$from_source"
refuses "names no sourceArchive for viofs" "$DOWNLOADS" beta sources_in 0.4.0 "$official"
takes "$DOWNLOADS" beta sources_in 0.4.0 "$from_source"
echo '{"sourceArchive": {"commit": "0123456789abcdef0123456789abcdef01234567"}}' \
    >"$EDITION/ThirdParty/virtio-win/component.json"
takes "" "" sources_in 1.0.0 "$official"
takes "$DOWNLOADS" beta sources_in 1.2.0 "$official"
takes "$DOWNLOADS" beta sources_in 0.4.0 "$official"

# check_edition_reach <version> <private package>: only osmatesd carries the private module; Release never reads TestEdition or TestAccount.
reach_of() {
    VERSION="$1"
    PRIVATE_EDITION="$2"
    check_edition_reach "$reach"
}
reach="$WORK/Reach.app"
spdx="$reach/Contents/Resources/Acknowledgments/OSMates.spdx.json"
reach_core="$reach/Contents/Frameworks/OSMatesCore.framework/Versions/A/OSMatesCore"
mkdir -p "$reach/Contents/MacOS" "$reach/Contents/Helpers/OSMatesWorker.app/Contents/MacOS" \
    "$reach/Contents/Helpers/OSMates App.app/Contents/MacOS" "$(dirname "$spdx")" "$(dirname "$reach_core")"
for file in MacOS/OSMates Helpers/osmates Helpers/osmates-remoted Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker \
    "Helpers/OSMates App.app/Contents/MacOS/OSMates App" Frameworks/OSMatesCore.framework/Versions/A/OSMatesCore; do
    echo program >"$reach/Contents/$file"
done
echo osmatesd >"$reach/Contents/Helpers/osmatesd"
echo '{"licenseDeclared": "MIT"}' >"$spdx"
refuses "osmatesd does not carry OSMatesPro" "" "" reach_of 1.0.0 "$from_source"
refuses "osmatesd does not carry OSMatesPro" "$DOWNLOADS" beta reach_of 1.2.0 "$from_source"
refuses "osmatesd does not carry OSMatesPro" "$DOWNLOADS" beta reach_of 0.4.0 "$official"
takes "$DOWNLOADS" beta reach_of 0.4.0 "$from_source"
echo '{"licenseDeclared": "MIT AND LicenseRef-OSMates-License-Agreement"}' >"$spdx"
refuses "declares the license agreement, but osmatesd does not carry" "$DOWNLOADS" beta \
    reach_of 0.4.0 "$from_source"
echo '$s10OSMatesPro0B7EditionV' >"$reach/Contents/Helpers/osmatesd"
takes "" "" reach_of 1.0.0 "$official"
takes "$DOWNLOADS" beta reach_of 1.2.0 "$official"
takes "$DOWNLOADS" beta reach_of 0.4.0 "$official"
echo '{"licenseDeclared": "MIT"}' >"$spdx"
refuses "does not declare the license agreement" "" "" reach_of 1.0.0 "$official"
refuses "does not declare the license agreement" "$DOWNLOADS" beta reach_of 0.4.0 "$official"
echo '{"licenseDeclared": "MIT AND LicenseRef-OSMates-License-Agreement"}' >"$spdx"
echo '$s10OSMatesPro0B7EditionV' >"$reach/Contents/Helpers/osmates"
refuses "osmates carries OSMatesPro" "" "" reach_of 1.0.0 "$official"
echo program >"$reach/Contents/Helpers/osmates"
echo '$s10OSMatesPro0B7EditionV' >"$reach/Contents/Helpers/OSMates App.app/Contents/MacOS/OSMates App"
refuses "OSMates App carries OSMatesPro" "" "" reach_of 1.0.0 "$official"
echo program >"$reach/Contents/Helpers/OSMates App.app/Contents/MacOS/OSMates App"
# A module in the shared framework is in every program.
echo '$s10OSMatesPro0B7EditionV' >"$reach_core"
refuses "OSMatesCore carries OSMatesPro" "" "" reach_of 1.0.0 "$official"
echo TestAccount >"$reach_core"
refuses "OSMatesCore reads the TestAccount default" "" "" reach_of 1.0.0 "$official"
echo program >"$reach_core"
echo TestEdition >>"$reach/Contents/Helpers/osmatesd"
refuses "reads the TestEdition default" "" "" reach_of 1.0.0 "$official"
echo '$s10OSMatesPro0B7EditionV' >"$reach/Contents/Helpers/osmatesd"
echo '$s13OSMatesDaemon11TestAccountV' >>"$reach/Contents/Helpers/osmatesd"
refuses "reads the TestAccount default" "" "" reach_of 1.0.0 "$official"
refuses "reads the TestAccount default" "$DOWNLOADS" beta reach_of 1.2.0 "$official"
echo osmatesd >"$reach/Contents/Helpers/osmatesd"
echo TestAccount >>"$reach/Contents/Helpers/osmatesd"
echo '{"licenseDeclared": "MIT"}' >"$spdx"
refuses "reads the TestAccount default" "$DOWNLOADS" beta reach_of 0.4.0 "$from_source"
echo osmatesd >"$reach/Contents/Helpers/osmatesd"
takes "$DOWNLOADS" beta reach_of 0.4.0 "$from_source"
echo TestMacOSVersion >>"$reach/Contents/Helpers/osmatesd"
refuses "reads the TestMacOSVersion default" "$DOWNLOADS" beta reach_of 0.4.0 "$from_source"
echo osmatesd >"$reach/Contents/Helpers/osmatesd"

# The notes link the SBOM and the source archive in the tag's release, and the release before in its own.
notes_in() {
    ROOT="$WORK/root"
    OUT="$WORK/out"
    VERSION=0.3.0
    notes
}
mkdir -p "$WORK/root/docs/releases" "$WORK/out/feed" "$WORK/out/beside"
printf '## Added\n\n- Beta updates.\n' >"$WORK/root/docs/releases/0.3.0.md"
printf '# Known issues\n\n## Windows\n\nSee [the agent](windows-guest-agent.md).\n' >"$WORK/out/known-issues.md"
touch "$WORK/out/beside/winfsp-2.1-source.tar.gz"
cat >"$WORK/out/feed/appcast.xml" <<'EOF'
<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
    <channel>
        <item><title>0.2.0</title><sparkle:version>0.2.0</sparkle:version></item>
    </channel>
</rss>
EOF
echo '[{"tag_name": "v0.2.0-beta.1", "assets": [{"name": "OSMates-0.2.0.dmg"}]}]' >"$WORK/out/feed/releases.json"
takes "$DOWNLOADS" beta notes_in
for link in "(${DOWNLOADS}OSMates-0.3.0.spdx.json)" "(${DOWNLOADS}winfsp-2.1-source.tar.gz)" \
    "($RELEASES/v0.2.0-beta.1/OSMates-0.2.0.dmg)"; do
    grep -qF "$link" "$WORK/out/feed/OSMates-0.3.0.md" || fail "the notes do not link $link"
done
if grep -q downloads.osmates.com "$WORK/out/feed/OSMates-0.3.0.md"; then
    fail "the notes link downloads.osmates.com, not the releases on GitHub"
fi
grep -qF '### Windows' "$WORK/out/feed/OSMates-0.3.0.md" || fail "the notes leave out the known issue"
echo '[]' >"$WORK/out/feed/releases.json"
refuses "no single published GitHub release has OSMates-0.2.0.dmg" "$DOWNLOADS" beta notes_in

# The known issues of osmates/docs at one commit, from a checkout or through gh, and docs.json naming it (ADR-0214).
docs_in() {
    OUT="$WORK/docs-out"
    rm -rf "$OUT"
    mkdir -p "$OUT"
    known_issues
}

# reads <commit> <text>: the step takes the known issues at that commit, which docs.json names.
reads() {
    takes "" "" docs_in
    [[ "$(jq -r .commit "$WORK/docs-out/docs.json" 2>/dev/null)" == "$1" ]] ||
        fail "docs.json names $(cat "$WORK/docs-out/docs.json" 2>/dev/null), not $1"
    [[ "$(cat "$WORK/docs-out/known-issues.md" 2>/dev/null)" == "$2" ]] ||
        fail "the known issues of $1 are not $2: $(cat "$WORK/docs-out/known-issues.md" 2>/dev/null)"
}

DOCS="$WORK/docs"
docs_git() {
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$DOCS" -c user.name=Docs -c user.email=docs@example.com \
        "$@"
}
mkdir -p "$DOCS/guide"
docs_git init -q -b main
echo '# OSMates docs' >"$DOCS/README.md"
docs_git add -A
docs_git commit -qm "No known issues yet"
bare="$(docs_git rev-parse HEAD)"
echo '# Known issues' >"$DOCS/guide/known-issues.md"
docs_git add -A
docs_git commit -qm "Known issues"
first="$(docs_git rev-parse HEAD)"
echo '# Known issues, again' >"$DOCS/guide/known-issues.md"
docs_git commit -qam "Known issues, again"
second="$(docs_git rev-parse HEAD)"
docs_git checkout -q -b draft
echo '# Known issues, draft' >"$DOCS/guide/known-issues.md"
docs_git commit -qam "Draft"
draft="$(docs_git rev-parse HEAD)"
docs_git checkout -q main
echo 'Not committed.' >>"$DOCS/guide/known-issues.md"

export OSMATES_DOCS="$DOCS"
reads "$second" '# Known issues, again'
export OSMATES_DOCS_COMMIT="$first"
reads "$first" '# Known issues'
OSMATES_DOCS_COMMIT="$bare"
refuses "osmates/docs has no guide/known-issues.md at $bare" "" "" docs_in
OSMATES_DOCS_COMMIT="$draft"
refuses "$draft isn't on the main branch of osmates/docs" "" "" docs_in
OSMATES_DOCS_COMMIT=nope
refuses "OSMATES_DOCS has no commit nope of osmates/docs" "" "" docs_in
unset OSMATES_DOCS_COMMIT
OSMATES_DOCS="$WORK/nowhere"
refuses "OSMATES_DOCS has no commit HEAD of osmates/docs" "" "" docs_in
unset OSMATES_DOCS

export FAKE_GH_DOCS="$WORK/gh-docs" FAKE_GH_COMMIT=0123456789abcdef0123456789abcdef01234567
mkdir -p "$FAKE_GH_DOCS/guide"
echo '# Known issues on GitHub' >"$FAKE_GH_DOCS/guide/known-issues.md"
reads "$FAKE_GH_COMMIT" '# Known issues on GitHub'
echo 'Known issues without a title' >"$FAKE_GH_DOCS/guide/known-issues.md"
refuses "guide/known-issues.md at $FAKE_GH_COMMIT doesn't start with its title" "" "" docs_in
rm "$FAKE_GH_DOCS/guide/known-issues.md"
refuses "osmates/docs has no guide/known-issues.md at $FAKE_GH_COMMIT" "" "" docs_in

# A dry run lists what a release would refuse and goes on; a release stops at it.
gated() {
    DRY_RUN="${1:-}"
    refused() { die "the soak is missing"; }
    passed() { :; }
    gate refused
    gate passed
    [[ "${REFUSALS[*]:-}" == "the soak is missing" ]] || die "the dry run lists '${REFUSALS[*]:-}'"
}
takes "" "" gated dry
refuses "the soak is missing" "" "" gated

# The tag the release job builds: make tag on the release Mac checks what needs no build, then pushes a signed,
# annotated tag of main's commit naming the known issues; check-tag in the job takes only such a tag. Git reads no
# configuration of the person's, and signs with a throwaway SSH key.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
ORIGIN="$WORK/origin.git"
TAGGED="$WORK/tagged"
FEEDS="$WORK/feeds"
ssh-keygen -q -t ed25519 -N '' -C 'OSMates tests' -f "$WORK/signing-key"
signed() {
    git -C "$1" config user.name OSMates
    git -C "$1" config user.email tests@osmates.invalid
    git -C "$1" config gpg.format ssh
    git -C "$1" config user.signingkey "$WORK/signing-key"
    git -C "$1" config commit.gpgsign false
}
git init -q --bare -b main "$ORIGIN"
git init -q -b main "$TAGGED"
signed "$TAGGED"
git -C "$TAGGED" remote add origin "$ORIGIN"
mkdir -p "$TAGGED/Configs" "$TAGGED/docs/releases" "$TAGGED/Packages"
printf 'MARKETING_VERSION = 0.3.0\nMACOSX_DEPLOYMENT_TARGET = 26.4\n' >"$TAGGED/Configs/Shared.xcconfig"
printf '## Added\n\n- Things.\n' >"$TAGGED/docs/releases/0.3.0.md"
echo code >"$TAGGED/Packages/code"
git -C "$TAGGED" add -A
git -C "$TAGGED" commit -q -m code
code_commit="$(git -C "$TAGGED" rev-parse HEAD)"
git -C "$TAGGED" push -q origin main
git init -q -b main "$FEEDS"
signed "$FEEDS"
git -C "$FEEDS" switch -q --orphan appcast
cat >"$FEEDS/appcast.xml" <<'EOF'
<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
    <channel>
        <item><title>0.2.0</title><sparkle:version>0.2.0</sparkle:version><sparkle:channel>beta</sparkle:channel></item>
    </channel>
</rss>
EOF
git -C "$FEEDS" add appcast.xml
git -C "$FEEDS" commit -q -m "the published feed"
export FAKE_GH="$WORK/gh" OSMATES_APPCAST_REMOTE="$FEEDS" FAKE_GH_DOCS="$WORK/known-issues"
export FAKE_GH_COMMIT=89abcdef0123456789abcdef0123456789abcdef FAKE_GH_DOCS_MAIN=89abcdef0123456789abcdef0123456789abcdef
mkdir -p "$FAKE_GH" "$FAKE_GH_DOCS/guide"
echo '# Known issues' >"$FAKE_GH_DOCS/guide/known-issues.md"
echo '[]' >"$FAKE_GH/releases.json"
: >"$FAKE_GH/verified-tags"

# make_tag <tag> in $TAGGED, whose official checks pass, on macOS 27's SDK.
tagging() {
    ROOT="$TAGGED"
    TAG="$1"
    check_aggregate_sources() { :; }
    check_association() { :; }
    check_pricing() { :; }
    sdk_version() { echo 27.1; }
    make_tag
}
refuses "v0.3.0 is a release of the default channel before 1.0.0" "" "" tagging v0.3.0
refuses "docs/releases/0.4.0.md is missing" "" "" tagging v0.4.0-beta.1
printf '## Added\n\n- More.\n' >"$TAGGED/docs/releases/0.4.0.md"
refuses "MARKETING_VERSION in Configs/Shared.xcconfig is 0.3.0, not 0.4.0" "" "" tagging v0.4.0-beta.1
rm "$TAGGED/docs/releases/0.4.0.md"
echo "not committed" >"$TAGGED/Packages/new"
refuses "the build would take files no commit has: Packages/new" "" "" tagging v0.3.0-beta.1
rm "$TAGGED/Packages/new"
git -C "$TAGGED" commit -q --allow-empty -m "not pushed"
refuses "HEAD is not origin's main" "" "" tagging v0.3.0-beta.1
git -C "$TAGGED" reset -q --hard origin/main
sed -i '' 's/<item><title>0.2.0/<item><title>0.3.0/; s/>0.2.0</>0.3.0</' "$FEEDS/appcast.xml"
git -C "$FEEDS" commit -q -am "0.3.0 is published"
refuses "0.3.0 is not newer than 0.3.0" "" "" tagging v0.3.0-beta.1
git -C "$FEEDS" reset -q --hard HEAD~1
# A release of the default channel needs its soak's record before its tag.
sed -i '' 's/0\.3\.0/1.0.0/' "$TAGGED/Configs/Shared.xcconfig"
cp "$TAGGED/docs/releases/0.3.0.md" "$TAGGED/docs/releases/1.0.0.md"
git -C "$TAGGED" add -A
git -C "$TAGGED" commit -q -m "1.0.0"
git -C "$TAGGED" push -q origin main
refuses "docs/soak/1.0.0 has no committed passing soak of this commit's code on macOS 27: run" "" "" tagging v1.0.0
git -C "$TAGGED" reset -q --hard HEAD~1
git -C "$TAGGED" push -q --force origin main
# A beta ships without one, but not with a record of other code.
mkdir -p "$TAGGED/docs/soak/0.3.0"
jq -n --arg commit "$code_commit" '{macOS: "27.1", result: "passed", partial: false, build: "release", clean: true,
    commit: $commit}' >"$TAGGED/docs/soak/0.3.0/apple-m4-pro-macos-27.json"
echo "changed after the soak" >"$TAGGED/Packages/code"
git -C "$TAGGED" add -A
git -C "$TAGGED" commit -q -m "a change and an earlier soak's record"
git -C "$TAGGED" push -q origin main
refuses "soaked $code_commit, and Packages/code changed since" "" "" tagging v0.3.0-beta.1
git -C "$TAGGED" rm -q -r docs/soak
git -C "$TAGGED" commit -q -m "no soak record"
git -C "$TAGGED" push -q origin main
output="$(step "" "" tagging v0.3.0-beta.1 2>&1)" || fail "make tag refused a beta without a soak record: $output"
[[ "$output" != *soak* ]] || fail "make tag of a beta without a soak record says: $output"
message="$(git -C "$ORIGIN" tag -l --format='%(contents)' v0.3.0-beta.1)"
[[ "$(git -C "$ORIGIN" cat-file -t v0.3.0-beta.1)" == tag ]] || fail "make tag pushed no annotated tag"
[[ "$message" == "OSMates 0.3.0"$'\n\n'"Known issues: osmates/docs@$FAKE_GH_COMMIT"$'\n'"-----BEGIN SSH SIGNATURE-----"* ]] ||
    fail "make tag's tag says $message"
[[ "$(git -C "$ORIGIN" rev-parse 'v0.3.0-beta.1^{commit}')" == "$(git -C "$TAGGED" rev-parse HEAD)" ]] ||
    fail "make tag did not tag main's commit"
refuses "v0.3.0-beta.1 exists already" "" "" tagging v0.3.0-beta.1

# checked <tag> in a checkout of the tag's commit, as actions/checkout leaves it.
JOB="$WORK/job"
git clone -q "$ORIGIN" "$JOB"
signed "$JOB"
checked() {
    ROOT="$JOB"
    TAG="$1"
    git -C "$JOB" checkout -q --detach "$TAG^{commit}"
    check_tag
}
refuses "GitHub does not verify v0.3.0-beta.1's signature" "" "" checked v0.3.0-beta.1
git -C "$ORIGIN" rev-parse v0.3.0-beta.1 >>"$FAKE_GH/verified-tags"
takes "" "" checked v0.3.0-beta.1
FAKE_GH_DOCS_MAIN="" refuses "$FAKE_GH_COMMIT isn't on the main branch of osmates/docs" "" "" checked v0.3.0-beta.1
echo '[{"id": 1, "tag_name": "v0.3.0-beta.1", "draft": false, "assets": []}]' >"$FAKE_GH/releases.json"
refuses "a published release has v0.3.0-beta.1: OSMates 0.3.0 is released" "" "" checked v0.3.0-beta.1
echo '[{"id": 1, "tag_name": "v0.3.0-beta.1", "draft": true, "assets": []}]' >"$FAKE_GH/releases.json"
takes "" "" checked v0.3.0-beta.1
echo '[]' >"$FAKE_GH/releases.json"
git -C "$TAGGED" tag v0.3.0-beta.2
git -C "$TAGGED" push -q origin v0.3.0-beta.2
git -C "$JOB" fetch -q origin
refuses "v0.3.0-beta.2 is a lightweight tag" "" "" checked v0.3.0-beta.2
git -C "$TAGGED" switch -q -c elsewhere
git -C "$TAGGED" commit -q --allow-empty -m "off main"
git -C "$TAGGED" tag -s -m "OSMates 0.3.0" -m "Known issues: osmates/docs@$FAKE_GH_COMMIT" v0.3.0-beta.3
git -C "$TAGGED" push -q origin elsewhere v0.3.0-beta.3
git -C "$ORIGIN" rev-parse v0.3.0-beta.3 >>"$FAKE_GH/verified-tags"
git -C "$JOB" fetch -q origin
refuses "v0.3.0-beta.3's commit is not on main" "" "" checked v0.3.0-beta.3
git -C "$TAGGED" switch -q main
git -C "$TAGGED" tag -s -m "OSMates 0.3.0" v0.3.0-beta.4
git -C "$TAGGED" push -q origin v0.3.0-beta.4
git -C "$ORIGIN" rev-parse v0.3.0-beta.4 >>"$FAKE_GH/verified-tags"
git -C "$JOB" fetch -q origin
refuses "v0.3.0-beta.4's message names no known issues" "" "" checked v0.3.0-beta.4
unset GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM

# publish.sh against scripts/test/fakes/gh and the files the published release serves through scripts/test/fakes/curl.
export FAKE_CURL_FILES="$WORK/served"
STAGED="$WORK/staged"
reset_github() {
    rm -rf "$FAKE_GH" "$FAKE_CURL_FILES" "$STAGED"
    mkdir -p "$FAKE_GH/commits" "$FAKE_CURL_FILES" "$STAGED/assets"
    echo '[]' >"$FAKE_GH/releases.json"
    echo 0123456789abcdef0123456789abcdef01234567 >"$FAKE_GH/commits/v0.3.0-beta.1"
    echo fedcba9876543210fedcba9876543210fedcba98 >"$FAKE_GH/site"
    echo '<rss>0.2.0</rss>' >"$FAKE_GH/appcast.xml"
    echo dmg >"$STAGED/assets/OSMates-0.3.0.dmg"
    echo spdx >"$STAGED/assets/OSMates-0.3.0.spdx.json"
    echo delta >"$STAGED/assets/OSMates0.3.0-0.2.0.delta"
    echo '## Added' >"$STAGED/notes.md"
    echo '<rss>0.3.0</rss>' >"$STAGED/appcast.xml"
    jq -n --arg blob "$(git hash-object "$FAKE_GH/appcast.xml")" \
        '{tag: "v0.3.0-beta.1", version: "0.3.0", channel: "beta", appcastBlob: $blob}' >"$STAGED/release.json"
}

publish() {
    env OSMATES_PUBLISH_WAIT=1 OSMATES_PUBLISH_INTERVAL=0 "$@" 2>&1
}

publishes() {
    local output
    output="$(publish "$SCRIPTS/../release/publish.sh" "$@")" || fail "publish.sh $* was refused: $output"
    echo "$output"
}

stops() {
    local reason="$1" output
    shift
    if output="$(publish "$SCRIPTS/../release/publish.sh" "$@")"; then
        fail "publish.sh $* was taken"
    elif [[ "$output" != *"$reason"* ]]; then
        fail "publish.sh $* was refused for another reason: $output"
    fi
}

reset_github
stops "v0.3.0-beta.1 is not published, and the appcast names its files" appcast v0.3.0-beta.1 "$STAGED"
stops "$STAGED is the release of v0.3.0-beta.1, not v0.3.0-beta.2" release v0.3.0-beta.2 "$STAGED"
echo '[{"id": 7, "tag_name": "v0.3.0-beta.1", "draft": true, "assets": []}]' >"$FAKE_GH/releases.json"
publishes release v0.3.0-beta.1 "$STAGED" >/dev/null
[[ "$(jq -c '[.[] | {id, tag_name, draft, prerelease, latest}]' "$FAKE_GH/releases.json")" == \
    '[{"id":1,"tag_name":"v0.3.0-beta.1","draft":false,"prerelease":true,"latest":false}]' ]] ||
    fail "publish.sh left $(jq -c . "$FAKE_GH/releases.json")"
for name in OSMates-0.3.0.dmg OSMates-0.3.0.spdx.json OSMates0.3.0-0.2.0.delta; do
    grep -qx "HEAD $RELEASES/v0.3.0-beta.1/$name" "$FAKE_CURL_FILES/.requests" ||
        fail "publish.sh did not download $name back"
done
[[ "$(publishes release v0.3.0-beta.1 "$STAGED")" == "The release v0.3.0-beta.1 is published with these files already." ]] ||
    fail "a second publish.sh release did not pass"
echo "another build" >"$STAGED/assets/OSMates-0.3.0.dmg"
stops "the published release v0.3.0-beta.1 has other files than this build" release v0.3.0-beta.1 "$STAGED"

reset_github
FAKE_GH_CORRUPT=OSMates-0.3.0.dmg stops "the draft of v0.3.0-beta.1 does not have the build's files and digests" \
    release v0.3.0-beta.1 "$STAGED"
[[ "$(jq -r '.[0].draft' "$FAKE_GH/releases.json")" == true ]] || fail "a release whose digests differ was published"
publishes release v0.3.0-beta.1 "$STAGED" >/dev/null
[[ "$(jq '[.[] | select(.tag_name == "v0.3.0-beta.1")] | length' "$FAKE_GH/releases.json")" == 1 ]] ||
    fail "the earlier draft is still there"

publishes appcast v0.3.0-beta.1 "$STAGED" >/dev/null
cmp -s "$FAKE_GH/appcast.xml" "$STAGED/appcast.xml" || fail "the branch appcast does not have the new feed"
[[ "$(cat "$FAKE_GH/commit-messages")" == "OSMates 0.3.0" ]] || fail "the appcast's commit is $(cat "$FAKE_GH/commit-messages")"
grep -qx "GET https://osmates.github.io/osmates/appcast.xml" "$FAKE_CURL_FILES/.requests" ||
    fail "publish.sh did not wait for GitHub Pages"
[[ "$(publishes appcast v0.3.0-beta.1 "$STAGED" | head -1)" == "The branch appcast has this appcast already." ]] ||
    fail "a second publish.sh appcast committed again"
echo '<rss>another</rss>' >"$FAKE_GH/appcast.xml"
stops "the branch appcast changed since the build read its appcast" appcast v0.3.0-beta.1 "$STAGED"
cp "$STAGED/appcast.xml" "$FAKE_GH/appcast.xml"
rm "$FAKE_CURL_FILES/downloads.osmates.com/appcast.xml"
FAKE_GH_PAGES_ONLY=1 stops "https://downloads.osmates.com/appcast.xml does not serve the new appcast" \
    appcast v0.3.0-beta.1 "$STAGED"

publishes site v0.3.0-beta.1 >/dev/null
[[ "$(cat "$FAKE_GH/site")" == 0123456789abcdef0123456789abcdef01234567 ]] || fail "site is at $(cat "$FAKE_GH/site")"
[[ "$(publishes site v0.3.0-beta.1)" == "The branch site is at v0.3.0-beta.1 already." ]] || fail "site moved again"
echo fedcba9876543210fedcba9876543210fedcba98 >"$FAKE_GH/site"
touch "$FAKE_GH/site-refused"
stops 'git push --force origin v0.3.0-beta.1^{commit}:refs/heads/site' site v0.3.0-beta.1

# The dSYMs go encrypted to a recipient of age, never the placeholder release.yml starts with.
encrypted() {
    DSYM_RECIPIENT="$1"
    ROOT="$WORK/dsyms/root"
    STAGE="$WORK/dsyms/stage"
    mkdir -p "$STAGE/assets" "$ROOT/.build/release/0.3.0"
    echo dsyms >"$ROOT/.build/release/0.3.0/OSMates-0.3.0-dSYMs.zip"
    encrypt_dsyms v0.3.0-beta.1
}
for recipient in "" age1replacewiththepublickeyofstepc1 not-a-key; do
    refuses "DSYM_RECIPIENT is '$recipient', not the public key of age" "" "" encrypted "$recipient"
done
if command -v age-keygen >/dev/null; then
    age-keygen -o "$WORK/dsym.agekey" 2>/dev/null
    takes "" "" encrypted "$(age-keygen -y "$WORK/dsym.agekey")"
    [[ "$(age --decrypt --identity "$WORK/dsym.agekey" "$WORK/dsyms/stage/assets/OSMates-0.3.0-dSYMs.zip.age")" == dsyms ]] ||
        fail "the encrypted dSYMs do not decrypt to the build's"
fi

# dmgbuild joins the disk image's background renders with tiffutil -cathidpicheck, which only warns when the second is
# not the first at twice its size (ADR-0213).
layout="$SCRIPTS/../release/dmg"
pairing="$(tiffutil -cathidpicheck "$layout/background.png" "$layout/background@2x.png" -out "$WORK/background.tiff" 2>&1)"
[[ "$pairing" != *Warning* ]] || fail "background@2x.png is not background.png at twice its size: $pairing"
drawn="$(sed -n 's/^<svg .* width="\([0-9]*\)" height="\([0-9]*\)".*/\1 \2/p' "$layout/background.svg")"
rendered="$(sips -g pixelWidth -g pixelHeight "$layout/background.png" | awk '/pixel/ { printf "%s%s", sep, $2; sep = " " }')"
[[ -n "$drawn" && "$drawn" == "$rendered" ]] ||
    fail "background.png is $rendered points, background.svg $drawn: run render-background.swift again"

if [[ $failures -gt 0 ]]; then
    exit 1
fi
echo "release.sh's tags, feed and downloads, its edition, date and soak records, the programs' slices and shared" \
    "framework, the worker's and the official app's profiles, the launcher template's team and entitlements, the" \
    "notes' links and known issues, make tag, check-tag, the dSYMs, publish.sh and the disk image's background: all" \
    "cases passed."
