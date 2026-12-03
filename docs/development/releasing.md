# Release OSMates

Prepare release notes, signing credentials, a notarized disk image and its published update feed.

## Version and notes

A release's version is `MARKETING_VERSION` in `Configs/Shared.xcconfig`: each beta is `0.N.0`, counting up from 0.1.0,
a fix `0.N.P`, and 1.0.0 is the first stable release. `CFBundleVersion` is the same number, which Sparkle compares, and a version is
published once ([ADR-0083](../adr/0083-notarized-releases-and-sparkle-updates.md)). Set it in the release's pull
request, with the update's notes in `docs/releases/<version>.md`: no title, and only the Keep a Changelog headings that
apply, as `## Added`, `## Changed`, `## Deprecated`, `## Removed`, `## Fixed` and `## Security`, and links that are
absolute URLs. `make release` refuses a version without its notes. Sparkle shows them, then Known issues, the sections
of `guide/known-issues.md` in [osmates/docs](https://github.com/osmates/docs) with their links made absolute, among them
the unsigned Windows agent's, which links `https://osmates.com/docs/windows-guest-agent`
([ADR-0089](../adr/0089-windows-agent-versioning-and-signing.md) point 4), then links to
its SBOM and to WinFsp's source, which it puts beside the DMG
([ADR-0087](../adr/0087-open-source-notices-and-sbom.md)), then the release before it on its channel, from the
appcast, and the guide's way back to it
([ADR-0094](../adr/0094-snapshots-before-machine-version-changes.md)).

`make release` reads the known issues through `gh` at the commit `main` of osmates/docs is on, or from a checkout of it
that `OSMATES_DOCS` names, at its `HEAD`. `OSMATES_DOCS_COMMIT` picks another commit. It writes the commit to
`.build/release/<version>/docs.json` and prints it; the tag's message names it
([ADR-0214](../adr/0214-user-guide-in-its-own-repository.md)).

## Build and publish

After the merge, make the release on a Mac from the merge commit on `main`. A beta:

```sh
make release VERSION=0.2.0 CHANNEL=beta      # .build/release/0.2.0: the notarized DMG, its checks, dSYMs, appcast
make publish VERSION=0.2.0                  # uploads feed/ to the bucket's root, behind OSMATES_DOWNLOADS
make announce VERSION=0.2.0                 # posts docs/releases/0.2.0.md to #osmates-releases, or skips without the webhook
```

A release of the default channel, from 1.0.0, is the same without `CHANNEL`, and also writes its Homebrew cask:

```sh
make release VERSION=1.0.0                  # the same, and .build/release/1.0.0/osmates.rb beside feed/
make publish VERSION=1.0.0
make announce VERSION=1.0.0
```

`make sbom DMG=<image>` writes a disk image's SPDX document and WinFsp's source beside it, by hand.

Once it is published, tag the merge commit `<tag>`: `v<version>`, or `v<version>-beta.<n>` for Sparkle's beta channel.
Push the tag and move the branch `site`, which osmates.com publishes the reference and release notes from, to it:

```sh
git tag -m "OSMates <version>" -m "Known issues: osmates/docs@<docs commit>" <tag> <commit>
git push origin <tag>
git push origin <tag>^{commit}:refs/heads/site
```

Git refuses the move when `site` has a docs fix cherry-picked since the last release. The tag's commit has that fix
from `main`, so add `--force`.

## Channels and downloads

Every build's `SUFeedURL` is `https://downloads.osmates.com/appcast.xml`, a literal in `OSMates/Info.plist`. That one
feed carries both channels: a beta's item has `<sparkle:channel>beta</sparkle:channel>`, and a release of the default
channel's has none. Until 1.0.0 it holds betas only. Only a release's build has Sparkle's key, and the updater starts
only with it, so no other build checks for updates
([ADR-0216](../adr/0216-one-public-appcast-for-both-channels.md)).

The Makefile sets `OSMATES_DOWNLOADS` to `https://downloads.osmates.com/`, the URL the appcast, the notes and the SBOM
name the files under. The R2 bucket `osmates-downloads` serves it at that address, with the feed and every file at its
root: `appcast.xml`, cached for five minutes, and each `OSMates-<version>.dmg`, delta, SPDX document and source
archive, cached for a year and never written again. On either channel, `make release` stops before building unless
the address is https without a query and ends in `/`, and unless `OSMates/Info.plist`'s `SUFeedURL` is
`<downloads>appcast.xml`, which it checks again in the built app.

Settings > Updates has Include beta versions, on by default in a build released with `CHANNEL=beta` and off otherwise;
while it is on, Sparkle takes the `beta` channel too. osmates.com's private beta page gates where testers find the disk
image, not the files. OSMates 0.1.0's feed, `https://osmates.com/beta/appcast.xml`, and its files under
`https://osmates.com/beta/files/` answer a permanent 301 to the same names on downloads.osmates.com.

A release of the default channel also gets its Homebrew cask, `.build/release/<version>/osmates.rb`, beside `feed/` and
not in it, so `make publish` never uploads it: `scripts/release/cask.sh write` fills
`scripts/release/homebrew/osmates.rb` with the version, the disk image's SHA-256 and the downloads URL, and its
livecheck reads the feed and skips beta items. A beta gets none: a cask would hand out the disk image past the gated
beta page. If betas go public, Homebrew's convention for another channel is a second cask, `osmates@beta`, in the same
tap. `make test` renders the cask with `scripts/test/test-cask.sh`, which needs no Homebrew, and `make cask-check`,
which CI runs when the cask's files change, checks the template with `brew style`, `brew audit --cask --strict` and
`brew livecheck` against `scripts/release/homebrew/appcast-fixture.xml` on 127.0.0.1, in a throwaway tap it removes
([ADR-0127](../adr/0127-command-line-installation-and-homebrew-cask.md)).

A build before 1.0.0, or one released with `CHANNEL=beta`, is a beta: About says so beside its version, and Help > Known
Issues links what it lacks
([ADR-0155](../adr/0155-library-window-and-shared-engine.md)).
`CHANNEL` sets the build setting `OSMATES_RELEASE_CHANNEL`, which the app's and the worker's Info.plist carry as
`OSMatesReleaseChannel` and the release checks
([ADR-0092](../adr/0092-publishing-docs-with-each-release.md)).
A release also sets `OSMATES_REPORTS_URL`, which the app's Info.plist carries as `OSMatesReportsURL`, and checks that
only the app's binary carries `OSMatesReports`, not the other programs or the framework they share
([ADR-0126](../adr/0126-optional-crash-reports-and-usage-statistics.md)).

## Release checks

`make release` first checks that the tree is committed, with no untracked file in the folders the build reads, that
`docs/soak/<version>` has a committed passing soak record of the release's code ([Release soak](guest-tests.md#release-soak)), and that every credential is
there, and names any that is not. Before anything is notarized it builds `osmates-sbom` and fetches
WinFsp's source and `pyspdxtools` 0.8.5 into `.build/sbom`, with its dependencies, each pinned by SHA-256 in
`scripts/build/spdx-tools-requirements.txt`; they need CPython 3.10 to 3.14 on the `PATH` (`brew install python@3.14`). After
stapling it writes `OSMates-<version>.spdx.json` for the app in the DMG, which `pyspdxtools` validates, and puts it and
`winfsp-2.1-source.tar.gz` beside the DMG in `feed/`, which `make publish` uploads.

A release of the default channel, a beta from 1.0.0, and a beta before 1.0.0 whose checkout has the private package are
the official app ([ADR-0164](../adr/0164-free-pro-and-team-editions.md)), which follows the editions through its
account. Only a beta before 1.0.0 may leave the private package out, and then gives everyone everything. Before
building, the official app stops unless:

- `Packages/OSMatesEdition/Pro` is a submodule the commit records, checked out at that commit with no changes;
- `ThirdParty/virtio-win/component.json` names viofs' source commit, which goes beside the DMG with WinFsp's, as the app
  hands WinFsp on under plain GPLv3;
- `https://api.osmates.com/v2/pricing` lists a `starter` license, each `starter` license lists every Pro code of
  `docs/reference/edition-features.json`, and each `team` license, while Team is for sale, lists every code. Before
  1.0.0, Pro is sold as early access, so each `starter` license also names in `updates_from` the release from 1.0.0 on
  that starts its year of updates ([ADR-0222](../adr/0222-pro-early-access-before-one-point-zero.md)). The check
  doesn't read `on_sale`, as a release comes before selling opens.

Once built, the official app stops unless `osmatesd` alone carries `OSMatesPro` and reads none of the Debug defaults
`TestEdition`, `TestAccount` and `TestMacOSVersion`. Every release writes the release commit's date in UTC to the app's
`OSMatesReleaseDate`, which Pro's year of updates covers releases by, and checks it. `appcast.sh write` dates the
release's appcast item with the same date, which the app's Sparkle delegate compares with the year of updates, and
checks it. See [Editions](building.md#editions).

After building, it checks the five programs and the framework they share:

- Every executable Mach-O in the bundle, `OSMatesCore.framework` and Sparkle included, is signed with the Developer ID
  Application identity, a secure timestamp and the hardened runtime, without `get-task-allow`.
- The floor ([ADR-0221](../adr/0221-current-and-previous-macos.md)): the app's and the worker's
  `LSMinimumSystemVersion` are `MACOSX_DEPLOYMENT_TARGET` of `Configs/Shared.xcconfig`, no program or library in the
  app but the macOS guest's tools needs a later macOS, as `vtool -show-build` reads each slice, none but Sparkle's
  universal framework has an x86_64 slice, as macOS 26 also runs on Intel Macs, and every Mach-O that loads
  AccessoryAccess or DiskImageKit, which macOS 26 lacks, loads it weakly. `appcast.sh` checks that Sparkle wrote the
  same floor as the item's `minimumSystemVersion`.
- Each slice of the app, `osmatesd`, the worker, `osmates` and `osmates-remoted` carries Enhanced Security's
  entitlements exactly as `ENHANCED_SECURITY` in `scripts/release/release.sh` lists them
  ([ADR-0181](../adr/0181-enhanced-security-for-mac-programs.md)). Change that list and the targets' entitlements files
  together; `scripts/test/test-release.sh` compares them.
- Each program has exactly the slices `PROGRAMS` in `release.sh` gives it: `arm64e` for `osmatesd`, `osmates` and
  `osmates-remoted`, `arm64` for the app and the worker.
- `check_shared_framework` finds one `OSMatesCore.framework`, in `Contents/Frameworks`, versioned, with the install name
  `@rpath/OSMatesCore.framework/Versions/A/OSMatesCore`, `arm64` and `arm64e`, no entitlements, and the name of each of
  its modules in `CORE_MODULES`. Each program loads it through exactly the rpaths `PROGRAMS` gives it, loads nothing else
  outside `/System` and `/usr/lib` but Sparkle in the app, and defines none of the framework's modules, by their names
  and their classes, which would then run as two copies
  ([ADR-0220](../adr/0220-shared-framework-and-arm64e-helpers.md)). `scripts/test/test-release.sh` holds
  `CORE_MODULES` to OSMatesCore's Swift targets.
- A module of the framework is in every process, so the checks that keep `OSMatesReports`, SwiftNIO,
  swift-certificates, BoringSSL, `OSMatesPro`, the Debug switches and the test defaults out of a program keep them out
  of the framework too.
- The app's App Intents metadata names the five intents and `MachineEntity` with four App Shortcuts on four intent types
  ([ADR-0180](../adr/0180-app-intents-for-library-machines.md)).

The worker must embed the installed `OSMates Worker Developer ID` profile and claim
`com.apple.developer.accessory-access.usb` in each slice. The archive names the profile through the worker's
`OSMATES_WORKER_PROFILE`, which other builds leave empty to sign automatically, and `Configs/ExportOptions.plist` maps
the worker to it.

The official app must embed the installed `OSMates Developer ID` profile and claim exactly
`webcredentials:account.tablepro.app`, `applinks:account.tablepro.app` and `applinks:osmates.com` in
`com.apple.developer.associated-domains` in each slice, so its sign-in in the browser comes back at
`https://account.tablepro.app/oauth/callback/osmates-macos`
([ADR-0212](../adr/0212-account-sign-in-and-entitlements.md)) and macOS opens a question's
`https://osmates.com/approval/<id>` link in it. Before the build, the release stops for the official app unless
`https://osmates.com/.well-known/apple-app-site-association` names `D7HJ5TFYCU.com.osmates.OSMates` for `/approval/`
([ADR-0077](../adr/0077-agent-permissions-approvals-and-leases.md) point 8). Its archive alone sets `OSMATES_APP_PROFILE` to the
profile and `OSMATES_APP_ENTITLEMENTS` to `OSMates/OSMatesOfficial.entitlements`, and its export maps
`com.osmates.OSMates` to the profile. A beta built without the private package must carry neither. No other bundle
may carry a profile.

### First release

A missing appcast can mean an unconfigured bucket, so the command stops without one. For the first release, use
`make release VERSION=0.1.0 CHANNEL=beta FIRST_RELEASE=1`. After its `make publish`, run `make announce VERSION=0.1.0`
with `DISCORD_RELEASES_WEBHOOK` set to the webhook URL, then tag it `v0.1.0-beta.1`, push the tag and move `site` to it,
which creates the branch:

```sh
git tag -m "OSMates 0.1.0" -m "Known issues: osmates/docs@<docs commit>" v0.1.0-beta.1 <commit>
git push origin v0.1.0-beta.1
git push origin v0.1.0-beta.1^{commit}:refs/heads/site
```

## Disk image

`make release` lays out the DMG with dmgbuild 2.0.0: OSMates.app and a link to Applications at fixed places on
`scripts/release/dmg/background.png`, a fixed window without toolbar or sidebar, and the app's icon for the volume's
([ADR-0213](../adr/0213-drag-to-install-disk-image.md)). It installs dmgbuild, ds_store and mac_alias into
`.build/dmgbuild` as wheels, each pinned by SHA-256 in `scripts/release/dmg/requirements.txt`, which needs CPython 3.11
or later on the `PATH`. To check the layout without a release, lay out a built app and open the image:

```sh
make dmg                                    # the tree's build into .build/dmg/OSMates.dmg
make dmg APP=<app> OUT=<image>              # another OSMates.app
diskutil image attach --readOnly .build/dmg/OSMates.dmg && open /Volumes/OSMates
```

`make dmg` neither signs nor notarizes. To change the background, edit `scripts/release/dmg/background.svg`, run
`swift scripts/release/dmg/render-background.swift` and commit the two PNGs it writes; `make test` checks they are the
SVG's size. Finder draws the labels black over the background in both appearances, so the ground stays light.

## Signing credentials

On a Mac, configure:

- the team's Developer ID Application and Developer ID Installer identities in the login keychain. Only the team's
  Account Holder makes them; choose the G2 Sub-CA, since a certificate of the previous one expires in February 2027;
- `notarytool`'s keychain profile `osmates-notary`:
  `xcrun notarytool store-credentials osmates-notary --key AuthKey_<id>.p8 --key-id <id> --issuer <issuer>`, with a
  team API key from App Store Connect;
- the worker's Developer ID provisioning profile `OSMates Worker Developer ID` in
  `~/Library/Developer/Xcode/UserData/Provisioning Profiles`, which authorizes its USB entitlement
  ([ADR-0191](../adr/0191-usb-devices-of-the-mac-in-virtualization-machines.md)). Make it on the developer portal's
  Profiles page as a Developer ID profile for the App ID `com.osmates.OSMates.Worker`, with its USB accessory and
  Enhanced Security capabilities and the Developer ID Application certificate whose private key is in the keychain, and
  make it again when that certificate changes. Keep it out of the repository. `make release` stops when it is missing,
  expired or for another team, App ID or certificate, when it lacks the entitlement or Enhanced Security's, which Xcode
  asks of a profile for a target that claims them, or when two installed profiles have the name;
- for the official app, its Developer ID provisioning profile `OSMates Developer ID` in the same folder, which
  authorizes its associated domains ([ADR-0212](../adr/0212-account-sign-in-and-entitlements.md)). Make it the same
  way for the App ID `com.osmates.OSMates`, with its Associated Domains and Enhanced Security capabilities.
  `make release` checks it as it checks the worker's, with the domains in place of the USB entitlement;
- Sparkle's EdDSA key in the login keychain under the account `osmates`, whose public key `scripts/release/release.sh` holds
  and passes to the release's archive alone. Other Debug and Release builds do not check for updates. Sparkle's tools are
  in `.build/xcode/SourcePackages/artifacts/sparkle/Sparkle/bin` after a build: `generate_keys --account osmates -p`
  prints the public key and `-x <file>` exports the private one. macOS may ask once whether `generate_appcast` and
  `sign_update` may use the key.

## Upload credentials and announcements

`make release` and `make publish` need the AWS CLI (`brew install awscli`), which speaks R2's S3 API, and
`R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY` and `R2_BUCKET` (`osmates-downloads`) in the environment,
from an R2 API token with Object Read & Write on that bucket. `scripts/release/appcast.sh` reads the published appcast
with `get-object` and looks for a published disk image with `head-object`, through `scripts/release/r2.sh`, in the
bucket itself rather than at its public address. `release.sh` hands the four values to it alone, never to the build.
`make publish` uploads what the bucket does not have, and stops at a file the bucket has with other bytes, since the
appcast describes the local one: once a disk image is up, its version is spent, and a release made again needs a new
`MARKETING_VERSION`.

`make announce` posts to `#osmates-releases` on Discord as OSMates, through `DISCORD_RELEASES_WEBHOOK` in the
environment, the channel's webhook URL: a line naming the version, then one embed with `docs/releases/<version>.md`,
cut before a heading to fit Discord's 4,096 characters, "Full notes in the update window." and a link to
`https://osmates.com/beta`, the private beta's page, with no mentions. That link changes when osmates.com's beta layer
goes. Without the webhook it says it skips. The URL reaches `curl` only through a config on a pipe. A post Discord
refuses fails `make announce` and leaves the release published; run `make announce` again.

`make test` runs these without the network: `scripts/test/test-announce.sh` checks the message and the post against
`scripts/test/fakes/curl`; `scripts/test/test-release.sh` and `scripts/test/test-appcast.sh` check the addresses and the
bucket's reads against `scripts/test/fakes/aws`; and `test-appcast.sh` adds a release of either channel to a feed of the
other with `scripts/test/fakes/sparkle`.

A release needs the network for timestamps and notarization. It downloads the appcast's disk images so Sparkle can
build delta updates.

## Check on the previous macOS

OSMates supports the current macOS and the previous one, from 26.4
([ADR-0221](../adr/0221-current-and-previous-macos.md)). Neither Virtualization nor Hypervisor runs inside a macOS
machine, so the paths of macOS 26 run on hardware only here: unit tests and `TestMacOSVersion` reach them on a Mac on
27, which is not the same. Before each release, check on a Mac on the newest 26.x, as 26.6 and 26.7 are most of 26, and
check the launch and the 26.6 rule on a Mac on 26.4 or 26.5. A second Mac kept on 26, macOS 26 on an external disk or a
second APFS volume, or an EC2 Mac, taken for at least 24 hours, will do. Take the release's notarized disk image, write
down what fails, and fix it or name it in the release's known issues.

1. **Install.** The disk image opens, the app drags to Applications, and its first launch passes Gatekeeper. On 26.3,
   LaunchServices refuses it with Apple's message naming 26.4.
2. **Launch and the daemon.** `osmatesd` registers through `SMAppService` and macOS's background item prompt
   ([ADR-0106](../adr/0106-first-launch-setup-and-machine-creation.md)). The worker, `osmates` and `osmates-remoted`
   start, and a peer of another signature is refused (`XPCPeerRequirement`). The official app signs in to its account
   and shows its edition.
3. **Libraries.** All five programs load `OSMatesCore.framework`, and none stops for AccessoryAccess or DiskImageKit,
   which load weakly. ANGLE, the Vulkan loader, KosmicKrisp and the render server, built at 26.4, load in a machine
   with 3D on the OSMates engine.
4. **arm64e.** `osmatesd`, `osmates` and `osmates-remoted`, which ship `arm64e` alone
   ([ADR-0220](../adr/0220-shared-framework-and-arm64e-helpers.md)), launch on 26.4, and `vmmap <pid>` shows them and
   `OSMatesCore.framework` mapped as `arm64e`, with Hypervisor and Virtualization working in those processes.
5. **Hardened process.** The five programs launch with the entitlements of
   [ADR-0181](../adr/0181-enhanced-security-for-mac-programs.md) point 1, and the system reports them for the running
   process. Note whether guard objects are on: version `2` of `enhanced-security-version-string` turns them on, and
   `no-guard-objects` is macOS 27's. Over the whole check, Console's Crash Reports has no report of an OSMates program,
   `EXC_GUARD` or a missing symbol included.
6. **The worker's entitlement.** The worker launches with `com.apple.developer.accessory-access.usb` and its Developer
   ID profile.
7. **Linux on Apple Virtualization.** Create Debian 13 from the library. Check the network, shares, saving and
   restoring memory with shares ([ADR-0082](../adr/0082-workspaces-and-shares-on-virtualization.md)), suspend and
   resume, snapshots with memory, a clone, Rosetta for Linux, which a Mac on 26 may need installed, and nested
   virtualization on an M3 or later. Debian 13 Desktop and Omarchy are made with 3D off and run on the 2D display.
8. **Linux on the OSMates engine.** 3D through Venus on KosmicKrisp, sound, a camera, a security key, suspend and
   resume. The library's Usage shows Mac CPU and Power, and Guest CPU reads "Needs macOS 27 or later".
9. **Windows on the engine.** Install from the ISO, which `diskutil image` mounts. Check the network, the network
   access policies (allowed destinations, blocked, the sandbox), a named host-only and a shared network
   ([ADR-0148](../adr/0148-named-host-only-and-shared-networks.md)), Windows 3D with DXVK and vkd3d-proton reporting
   tiled resources tier 1, which takes sparse placement from 26.4, the TPM, and suspend and resume.
10. **The release soak.** `scripts/release/release-soak.sh` passes on the Mac on 26, and its record is committed beside
    the one from a Mac on 27 ([Release soak](guest-tests.md#release-soak)).
11. **Guest suites.** The guest suites pass on 26, but those that need macOS 27, which skip themselves.
12. **Network and disk.** What the ADRs measured on 27 only: vmnet's start and stop
    ([ADR-0078](../adr/0078-network-start-and-readiness.md)), loopback isolation
    ([ADR-0153](../adr/0153-guest-isolation-from-host-loopback.md)), port forwards through the agent
    ([ADR-0084](../adr/0084-port-forwards-through-the-guest-agent.md)), the network sharing service with the firewall's
    stealth mode, and disk punch and flock ([ADR-0075](../adr/0075-disks-give-freed-blocks-back.md),
    [ADR-0124](../adr/0124-machine-listing-storage-accounting-and-backups.md)).
13. **macOS machines.** On 26.6 or later, a macOS 27 machine and a macOS 26 machine install through Setup Assistant,
    and the agent installs by hand from My Shared Files. On 26.4 or 26.5, a macOS 27 creation is refused with the 26.6
    note before its download, from Apple's newest image and from an IPSW. Start a macOS 27 machine made on a Mac on
    26.6 or later there too, and write down what Virtualization says, as OSMates refuses only the creation. The black
    screen after a guest update stays, as the known issue says.
14. **Gated features say why.** The machine window's USB menu and Machine Settings > USB, New Machine's 3D and Secure
    Boot rows, Machine Settings' 3D and Secure Boot notes, New Machine for macOS, and the command line's and MCP's
    refusals of `--3d`, `--secure-boot`, `macos-xcode` and a USB attach each say it needs macOS 27 or later.
15. **Moving between Macs.** Bring machines made on a Mac on 27:
    - a machine suspended there starts from its disk when its saved state holds one of the four macOS 27 ID registers
      or a pending SError;
    - a Linux machine with 3D on starts on the 2D display, and Machine Settings and `vm info` say why;
    - a Linux machine with Secure Boot on is refused until it's turned off, then starts, its firmware still checking
      signatures;
    - a Windows machine stays activated.
16. **Swaps.** Hang reports arrive with crash reports on (`MXMetricManager`). The setup assistant drafts with Apple
    Intelligence on. Shortcuts lists the actions and runs Start Machine in OSMates. A remote view works from this Mac
    of a machine on a Mac on 27, and the other way. A recording's video, clipboard images, recordings' screens, and
    sound in and out work.
17. **Accessibility.** The worker's alert names System Settings > Privacy & Security > Accessibility, and VoiceOver
    names the menu bar item OSMates.
18. **Updates.** Sparkle offers the release to a Mac on 26.4, and the Homebrew cask installs on 26.
19. **Interface.** The library, the creator, Settings and a machine window, in light and dark: no screenshot or review
    has seen macOS 26.

## Release soak and publication

Follow [Release soak](guest-tests.md#release-soak) to run the checks and commit the required record.
Keep the cumulative update pin in `scripts/test/fetch-test-tools.sh` current for the base's Windows version.

After `site` moves to the tag, update osmates.com's docs pin and deploy it the same day.
Until that deploy, a page new in the release returns 404; the release notes include known issues in full.

## Homebrew tap

A default-channel release's `.build/release/<version>/osmates.rb` goes to the Homebrew tap `osmates/homebrew-tap` as
`Casks/osmates.rb`, so that `brew install --cask osmates/tap/osmates` installs it. After `make publish`, check it
against the published files, then commit it to the tap and push:

```sh
scripts/release/cask.sh check --online .build/release/<version>/osmates.rb
tap="$(mktemp -d)/homebrew-tap"
gh repo clone osmates/homebrew-tap "$tap"
mkdir -p "$tap/Casks"
cp .build/release/<version>/osmates.rb "$tap/Casks/osmates.rb"
git -C "$tap" add Casks/osmates.rb
git -C "$tap" commit -m "osmates <version>"
git -C "$tap" push
```

Create the public tap once with `gh repo create osmates/homebrew-tap --public --add-readme`. A beta gets no cask, so
the first cask comes with 1.0.0. Publish the Homebrew install instructions when it is available.

## Test a release

[Release install tests](guest-tests.md#release-install-tests) cover Gatekeeper, first launch, updates and command-line
installation. [Update tests](guest-tests.md#update-tests) swap a build while machines run and check rollback.

See also: [Development docs](index.md), [Guest tests](guest-tests.md), [Writing docs](docs.md).
