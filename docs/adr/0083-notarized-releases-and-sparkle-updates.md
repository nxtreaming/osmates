---
status: accepted
date: 2026-10-25
---

# ADR-0083: A release is signed with Developer ID, notarized once as its disk image, and updates through Sparkle

## Context

Development builds are signed by Xcode with the team's development identity, CI's are not signed, and nothing is
notarized. ADR-0019 and ADR-0040 leave it to a release to sign the macOS agent and its package with Developer ID.

Apple's notary service takes code signed with a Developer ID certificate, with the hardened runtime, a secure timestamp
and no `get-task-allow`. Xcode adds the timestamp when it archives and exports; a signature made by a build phase needs
`--timestamp`, which needs the network. The service takes disk images and signed flat packages, and makes a ticket for
the file submitted and each file nested in it. Apple's packaging guide says to sign every nested container, notarize
only the outermost one, and staple the file that is distributed. Gatekeeper finds a ticket stapled or online.
Gatekeeper translocates a downloaded app that the person has not moved with Finder, such as one opened on its disk
image, to a random read-only place; Apple's guide says it does so at the first launch, and that an app the person moved
with Finder runs where it is.

The build phase of ADR-0040 signs the macOS agent with Xcode's identity and builds `OSMates Agent.pkg` unsigned. An
export signs the app again with Developer ID, but not a binary inside a package, so the archive itself has to be signed
with Developer ID for the agent in the package to be.

Sparkle 2 checks each update's EdDSA signature against the app's `SUPublicEDKey` and that the new app is signed by the
same team. `SUVerifyUpdateBeforeExtraction` checks it before extracting, and `SURequireSignedFeed` (2.9) requires a
signed appcast; `generate_appcast` signs the feed when the app asks for that. An item can be on a channel, which an
updater sees when its delegate's `allowedChannels(for:)` names it. Sparkle compares `CFBundleVersion`. It makes delta
updates from the earlier archives in the folder it works in, keeps the three newest items of each branch, and leaves an
item on the channel it was first published on. It asks on the second launch whether to check automatically, and has
automatic download and install off.

The release rules are: each beta is `0.N.0` counting up from 0.1.0, fixes `0.N.P`, 1.0.0 for the stable release, with
`MARKETING_VERSION` as the source and `CFBundleVersion` equal to it; downloads and the appcast on Cloudflare R2 at
`https://downloads.osmates.com`, with Sparkle's deltas; the stricter feed checks and Sparkle's defaults; one
notarization of the disk image, with a clean Mac's offline check to decide whether the app needs its own; a tag that
builds and publishes, with repository secrets while the repository is private.

## Decision

1. **Version.** `MARKETING_VERSION` in `Configs/Shared.xcconfig` is the release's version, three integers, and
   `CURRENT_PROJECT_VERSION` is `$(MARKETING_VERSION)`, so `CFBundleVersion` is the same. A release's tag is
   `v<version>`, or `v<version>-beta.<n>` for Sparkle's `beta` channel. A version is published once, on one channel: a
   release whose version is not newer than every item in the appcast is refused before it builds.
2. **Signing.** `scripts/release/release.sh` archives the `OSMates` scheme in Release with manual signing by the team's
   Developer ID Application identity, which Xcode signs with a secure timestamp, and exports it with the `developer-id`
   method (`Configs/ExportOptions.plist`). The agent's build phase adds `--timestamp` when it signs with a Developer ID
   Application identity, and signs `OSMates Agent.pkg` with the identity `OSMATES_INSTALLER_IDENTITY` names, which the
   release sets to the team's Developer ID Installer. Development builds keep automatic signing, no timestamp and an
   unsigned package; CI's checks stay unsigned.
3. **Checks of the app.** Before anything is submitted, the release checks: `codesign --verify --deep --strict`; that
   every Mach-O in the bundle and the agent in the package has the team's Developer ID Application authority, a secure
   timestamp, the hardened runtime and no `get-task-allow`; that the package has the team's Developer ID Installer
   signature with a trusted timestamp; that `GuestAgents.json`'s digests are those of the files in the bundle and of
   the agent in the package; and in the app's Info.plist the versions, `SUPublicEDKey`, `SUFeedURL` (the release's
   `OSMATES_FEED_URL`), `SUVerifyUpdateBeforeExtraction` and `SURequireSignedFeed`.
4. **Disk image and notarization.** `OSMates-<version>.dmg` is APFS with lzfse (`ULFO`), made with
   `diskutil image create from`, and holds the app and a link to Applications, with no background or layout. It is
   signed with the Developer ID Application identity and a timestamp, passes `hdiutil verify`, and is submitted once
   with `notarytool submit --wait`. The release keeps the notary log and fails on any issue in it, staples the image,
   runs `stapler validate`, and needs `spctl` to say `source=Notarized Developer ID` for the image (`--type open
   --context context:primary-signature`) and for the app inside it (`--type execute`). The app and the package are not
   stapled: stapling the package would change the app's sealed resources and `GuestAgents.json`, and stapling the app
   would change the image. If `IntegrationTests.ReleaseInstall` finds a copied app refused offline, the app is
   notarized and stapled before the image is made, and this point says so. The same image is the first download and
   Sparkle's update.
5. **Sparkle.** Sparkle 2.11.1, pinned exactly, as a package of the app target only. `OSMates/Info.plist` has
   `SUFeedURL` from the build setting `OSMATES_FEED_URL`, `SUPublicEDKey` from the build setting
   `SPARKLE_PUBLIC_ED_KEY`, `SUVerifyUpdateBeforeExtraction`, `SURequireSignedFeed`, `SUAllowsPackageUpdates` off and
   `SUEnableAutomaticChecks`. Only `scripts/release/release.sh` sets the settings, the key to the public key it holds
   and the feed to `make release`'s, and an app without both never starts its updater: every other build, in Debug or
   Release, Xcode's Profile action too, runs from a build folder, which a person updates by building. Sparkle's
   `LICENSE`, with the licenses of the code it carries, such as bsdiff's, which a binary has to reproduce, is in
   `ThirdParty/sparkle`, and the app carries it as `Resources/Licenses/Sparkle/LICENSE`. The updater starts once a launch
   with windows ends its first read of the edition, told or not, so `--register-daemon` and `--unregister-daemon` are
   not launches to Sparkle. The app makes `SPUUpdater` with Sparkle's standard user driver, as
   `SPUStandardUpdaterController` does, and
   `SoftwareUpdater` drives it through the port `SparkleUpdater`, which the app's `StandardSparkleUpdater` implements
   by forwarding each member to `SPUUpdater`; a start Sparkle refuses, which only a release built wrong meets, says Sparkle's reason in the Updates pane
   in place of the controller's alert (ADR-0154). Its own defaults stand. OSMates > Check for Updates… comes after About, disabled while Sparkle cannot check. Settings has
   an Updates pane with Sparkle's two settings, the automatic download disabled when Sparkle does not allow it, Include
   beta versions (the app's default `includesBetaVersions`, which adds `beta` to the allowed channels and resets
   Sparkle's cycle; a beta build allows `beta` without it), the last check and Check Now; in a build without a key it
   is disabled and says why. osmatesd reads the same feed once a day in a build with the key and tells a newer release,
   which only the app's Sparkle installs ([ADR-0240](0240-osmatesd-finds-newer-releases.md)). A beta's requests carry
   its Mac's token in `OSMates-Beta-Token` (ADR-0154).
6. **Appcast.** `scripts/release/appcast.sh fetch` reads `appcast.xml` from the branch `appcast` of this repository with
   git, records its blob, and refuses a version that is not newer than every item, and a tag or disk image name that a
   GitHub release already has. `generate_appcast` signs again everything in its folder, so before it runs the fetched
   feed has to pass `sign_update --verify`, and each disk image its items name, downloaded from its enclosure with
   `curl --fail --location --proto =https`, has to have its item's length and match its EdDSA signature. Then it adds
   the release with `--download-url-prefix https://github.com/osmates/osmates/releases/download/<tag>/`,
   `--channel beta` for a beta, the EdDSA key `SPARKLE_PRIVATE_KEY` gives on standard input or, on the release Mac, the
   login keychain's account `osmates`, and the release's notes, `OSMates-<version>.md`. It makes the deltas from the
   earlier disk images of each channel. `generate_appcast` gives its one prefix to every item whose disk image is in
   its folder, so `appcast.sh` then points each item's enclosure and deltas at the GitHub release that holds that file,
   found by its name among the published releases, and signs the feed again with `sign_update`. It checks the new
   item's URL, length, EdDSA signature, versions, `minimumSystemVersion` (the deployment target), channel and date,
   that it is the newest of its channel and that the other channel's newest item is still there, that every other
   item's files keep the lengths and signatures of the published feed, are in its own release and answer with their
   lengths, and the feed's signature with `sign_update --verify`.
7. **Hosting.** Each release is a GitHub release of its tag on osmates/osmates
   ([ADR-0230](0230-releases-built-and-hosted-on-github.md)): `OSMates-<version>.dmg`, its deltas, its SBOM and the
   source archives its SBOM names are its assets, and its notes its text. Releases are immutable, so a published file is
   never written again and stays at its URL. `appcast.xml` is the file of the branch `appcast`, which GitHub Pages
   serves at `https://osmates.github.io/osmates/appcast.xml`; the release changes it with one commit, refused when the
   branch has changed since the build read it, and only after every file it names is published. Every build's
   `SUFeedURL`, `https://downloads.osmates.com/appcast.xml`, answers a 302 there.
8. **One way to release.** A signed, annotated `v*` tag of `main`'s commit, which `make tag TAG=<tag>` makes and pushes,
   runs `.github/workflows/release.yml` on GitHub's `xcode-27` runner. Its `build` job, in the environment `release`,
   imports one `.p12` with both identities into a keychain file of its own, installs the two provisioning profiles,
   writes the notary API key to a file, runs `scripts/release/release.sh build <tag>` and then `feed <tag>`, and
   deletes the keychain, the key and the profiles at its end. Its `publish` job publishes the release and then the
   appcast, `site` moves the branch `site`, and `announce` posts the notes
   ([ADR-0154](0154-beta-updates-and-release-announcements.md) point 13). `make release TAG=<tag>` runs the same two
   steps on a Mac with the identities in its login keychain, the notarytool profile `osmates-notary` and Sparkle's key,
   and publishes nothing. Before it builds, `release.sh` checks the tag, that the tree is committed and that the
   folders the build reads contain no file outside the commit, and names every credential that is missing: an
   identity, a profile, the notary credentials, Sparkle's key. Sparkle's key reaches only the `feed` step, never the
   build, whose scripts include the build scripts of the agent's dependencies.
9. **Where the app runs from.** The app does not register `osmatesd` from a read-only volume, a disk image or a
   translocated copy, whose path goes away: Register is disabled with a message to move OSMates to Applications, and
   `--register-daemon` fails with the reason.
10. **Clean Mac.** `IntegrationTests.ReleaseInstall` installs macOS 27 from an IPSW in a new machine. The app signed by
    `make release`, a new copy for each language, opens there for the first time with the system's language German,
    Japanese and English, and refuses to register from a disk image. The notarized image, quarantined through
    `NSURLQuarantinePropertiesKey` as Safari's download, passes `spctl`. Opened in Finder, its app is dragged onto the
    Applications link, as a person installs it; that copy passes `spctl` offline, opens after Gatekeeper's question
    where it is, not translocated, and offers Register. A copy made in Downloads with `ditto`, as a tool other than
    Finder makes one, is translocated at its first launch and says to move OSMates; its second launch is recorded, since
    Apple's guide and others' reports differ on it. Last, Register in the window of the copy in Applications registers
    `osmatesd`, which answers with the release's version, and a Linux machine started there launches the copy's
    quarantined `OSMatesWorker` with no question from Gatekeeper and fails with Virtualization's reason, since a macOS
    guest runs no machines of its own. Then a standard account made with `sysadminctl` signs in at the login window,
    passes Setup Assistant's panes, opens the same copy and registers an `osmatesd` of its own, run as that account.
    With `OSMATES_RELEASE_PREVIOUS_DMG`, `updatesThroughSparkle` installs that earlier release on a second new machine
    the same way and registers it, turns on Include beta versions in Settings and chooses OSMates > Check for
    Updates…: Sparkle offers the feed's newest beta with its notes, installs it and relaunches the app, which
    Gatekeeper does not ask about; `osmatesd` keeps the earlier build until it restarts. It needs two published
    releases. The release's app also runs `IntegrationTests.CloudImages` and `IntegrationTests.GuestAgent` on the Mac.
    Dragging a new copy over a running old one and copies elsewhere leaving `osmatesd` alone are checked with
    updates while machines run ([ADR-0093](0093-daemon-updates-restore-running-machines.md)).

## Consequences

- A downloaded release opens with Gatekeeper's question once it is in Applications. Opened on the disk image, or as a
  copy Gatekeeper translocated, it asks to be moved first.
- A release needs the team's Developer ID Application and Installer identities, a team API key for `notarytool`, the
  EdDSA key and the two Developer ID provisioning profiles, as secrets of the environment `release`. After a lost EdDSA
  key, Sparkle refuses a feed signed with a new one for 20 days from the first failed check (its default
  `SUSignedFeedFailureExpirationInterval`, which the app does not set). Then it offers the update without automatic
  install or release notes, and takes the disk image only because it carries the team's Developer ID signature
  (point 4), which `SUVerifyUpdateBeforeExtraction` falls back on for a full update.
- A version is published once: once its GitHub release is published, a release made again needs a new
  `MARKETING_VERSION`. A run that failed before publishing leaves at most a draft, which the tag's next run deletes.
- Every release is built with the network: the timestamps, the notary service and the published appcast.
- The macOS agent's signature carries its time, so a release built afresh, as in CI, changes the agent's build, and
  macOS guests replace their agent once per release (ADR-0040).
- Only a build `release.sh` made checks for updates; any other's Updates pane says it does not.
- osmatesd finds updates while the app is closed too; only the app installs them.
- Each release downloads the disk images of the appcast's items, at most three per channel, for the deltas.
- The secrets are the environment `release`'s, which only a job on a `v*` tag reaches, and only the organization's
  admin may push such a tag.
- What an update does to running machines is the later ADR's. Until then, Sparkle replaces the bundle under a running
  `osmatesd`, which keeps the old build until it restarts, at logout or with Unregister and Register. Meanwhile the
  machines it starts run the new bundle's worker, and the relaunched app talks to the old daemon, so a release that
  changes the messages between them fails until `osmatesd` restarts.

## Alternatives

- The tag's version, with the commit count as `CFBundleVersion`: two numbers, and betas of one version that look alike.
- Cloudflare R2 for the files and the feed: a second host and its credential in every release, for files a GitHub
  release keeps at their URLs ([ADR-0230](0230-releases-built-and-hosted-on-github.md)).
- Notarizing the app, then the disk image, which Apple's guide does not ask for. It stays the fallback of point 4.
- Stapling the agent's package, which changes the app's seal.
- The key in every build, or in every Release build, Xcode's Profile action among them: either would offer releases to
  a build folder and ask Sparkle's question in UI tests.
- Release notes from an environment variable, which a release by tag cannot set.
- Building releases on the release Mac: the soak needs that Mac, the build doesn't, and a release from a tag runs the
  same steps where anyone can read them.
- Keeping every item in the appcast: a client needs only the newest, and deltas cover the three before it.
- Xcode's upload at export: `notarytool` is Apple's tool for a scripted build.

## Amendments

- Updating while machines run is decided in [ADR-0093](0093-daemon-updates-restore-running-machines.md), with suspension.
- Amends the build settings and CI of [ADR-0006](0006-project-structure-and-tooling.md): `CFBundleVersion` is the release version, the app's Info.plist
  file also holds Sparkle's keys, and a tag runs the release automation;
- Amends the consequence of [ADR-0019](0019-macos-guest-agent.md) on releases, and point 11 of [ADR-0040](0040-guest-agent-updates-itself.md): a release signs the
  agent's package with Developer ID Installer when it builds it, and the package is notarized inside the disk
  image, not on its own.
- Point 5 is amended by [ADR-0087](0087-open-source-notices-and-sbom.md): Sparkle's license is one of the app's acknowledgments, not a copy in
  `Resources/Licenses/Sparkle`.
- Points 6, 7 and 8 are amended by [ADR-0087](0087-open-source-notices-and-sbom.md): every release has notes, `docs/releases` ' text if there is any,
  then links to its SBOM and WinFsp's source (6); the bucket holds both beside the disk image, and
  `make publish` uploads them (7); `make release` writes the SPDX document and puts it and the source beside the
  disk image, and the automation keeps the SBOM with its artifacts and attests it once the repository is
  public (8).
- Point 6 is amended by [ADR-0089](0089-windows-agent-versioning-and-signing.md): after `docs/releases` ' text, the notes say that the Windows agent is
  unsigned and link to what that means.
- Points 3, 6 and 8 are amended by [ADR-0092](0092-publishing-docs-with-each-release.md): every release has `docs/releases/<version>.md`, and its notes carry the known
  issues of `docs/guide` (6); `make release` sets the build setting `OSMATES_RELEASE_CHANNEL` to its channel (8), and the
  release checks it as `OSMatesReleaseChannel` in the app's and the worker's Info.plist (3); the release automation skips
  the build of the version published last and moves the branch `site` to the tag (8). The last
  consequence, that `osmatesd` keeps the earlier build until it restarts, is replaced by [ADR-0093](0093-daemon-updates-restore-running-machines.md): an
  `osmatesd` whose bundle was replaced launches nothing, the new app drains it and registers the LaunchAgent
  again, and the machines come back; point 10's drag over a running copy and copies elsewhere are checked
  there.
- Point 7 is amended by [ADR-0094](0094-snapshots-before-machine-version-changes.md): no script deletes or rewrites a published disk image, so every release
  stays at its URL.
- Point 5 is amended by [ADR-0106](0106-first-launch-setup-and-machine-creation.md): Sparkle no longer asks at the second launch, and the welcome turns
  automatic checks on next to the line that says so.
- [ADR-0106](0106-first-launch-setup-and-machine-creation.md) adds to point 3 that `make release` checks `LSMinimumSystemVersion` 27.0 in the app and the worker, and
  amends points 9 and 10: from a read-only volume there is no Register, only the background service's
  explanation that says to move OSMates, and on the clean Mac the copy in Applications shows the welcome and
  registers without Register.
- Point 3 is amended by [ADR-0118](0118-windows-overnight-soak-before-release.md): `make release` also refuses a
  release of the default channel without a committed record that vouches for its code, and any release whose committed
  record doesn't (ADR-0118 point 17).
- Point 8 is amended by [ADR-0127](0127-command-line-installation-and-homebrew-cask.md): `make release` also writes the Homebrew cask of a release on the default
  channel, beside `feed/` and not in it, and the release automation commits it to the tap once the tap is
  set up.
- Points 3 and 8 are amended by [ADR-0126](0126-optional-crash-reports-and-usage-statistics.md): `make release` builds the app with `OSMatesReportsURL`, checks it in the
  built app as it checks Sparkle's keys, and fails when `osmatesd`, `osmates` or the worker carries
  `OSMatesReports`.
- Point 5 is amended on 2026-12-16: Sparkle 2.11.0, pinned exactly, with `SUAllowsPackageUpdates` off, since OSMates
  updates from a disk image only and Sparkle can't tell the version of a package. `make release` checks the key in the
  built app.
- Points 3, 5, 6, 7 and 8 are amended in place by [ADR-0154](0154-beta-updates-and-release-announcements.md) (2026-11-05): `SUFeedURL` is the build setting
  `OSMATES_FEED_URL`, which only `make release` sets, and the release checks the built app against it (3, 5); an app
  without a feed never starts its updater, a beta's requests carry its Mac's token in `OSMates-Beta-Token`, set before
  Sparkle starts, a beta build takes the beta channel without Include beta versions, and the app drives
  Sparkle's `SPUUpdater` through the port `SparkleUpdater`, a start Sparkle refuses saying why in the Updates pane
  in place of `SPUStandardUpdaterController`'s alert (5); the release reads the published appcast and disk images through R2's
  S3 API and names the files under `OSMATES_DOWNLOADS`, while the beta is private the folder `beta/` of
  `osmates-downloads` behind osmates.com's gated routes (6, 7); the release needs the R2 values to build, and the
  automation posts the notes to Discord after Publish (8).
- Amended by [ADR-0164](0164-free-pro-and-team-editions.md) on 2026-11-10: the app carries `OSMatesReleaseDate`, the release commit's date in UTC from
  `OSMATES_RELEASE_DATE`, which only `make release` sets and `verify_app` checks; a release of the default channel
  stops unless the private package is the submodule HEAD records and osmatesd alone carries it. Point 19 there: each
  appcast item is dated the release commit's date, which `appcast.sh write` sets and checks, and Sparkle's delegate
  offers a Pro Mac only the releases its year of updates covers, a later one after Install Anyway….
- Point 8 is amended on 2026-12-01: no GitHub Actions job makes releases. `make release`, `make publish` and
  `make announce` run on a Mac with the identities in its login keychain, then the release's commit is tagged and
  `site` moved to it by hand ([ADR-0092](0092-publishing-docs-with-each-release.md) point 6). No repository secret
  holds a credential.
- Points 4 and 9 are amended by [ADR-0213](0213-drag-to-install-disk-image.md) on 2026-12-02: dmgbuild lays out the
  disk image, a fixed window with a background that shows the drag from the app to the Applications link, and the
  app's icon for the volume's; a copy on a read-only volume or translocated asks at launch to be moved to Applications
  in Finder, and quits.
- Points 3, 5, 6, 7 and 8 are amended by [ADR-0216](0216-one-public-appcast-for-both-channels.md) on 2026-12-03: `SUFeedURL` is the literal
  `https://downloads.osmates.com/appcast.xml` in `OSMates/Info.plist`, which the release checks against
  `<downloads>appcast.xml`, and the updater starts with `SUPublicEDKey` alone (3, 5); Sparkle's requests carry no
  header, and Include beta versions is always shown, enabled while Sparkle runs, on by default in a beta build and off
  in a release (5); the feed and every file sit at the root of `osmates-downloads`, served at
  `https://downloads.osmates.com/`, with no `R2_FOLDER` (6, 7); both channels release to the same addresses (8).
- Point 7 and the release checks are amended by [ADR-0221](0221-current-and-previous-macos.md) (2026-12-03): the appcast
  item's `minimumSystemVersion` is the deployment target in `Configs/Shared.xcconfig`, 26.4, not 27.0.
- Amended by [ADR-0229](0229-public-repository-under-mit.md) on 2026-12-05: the repository is public. The context's
  repository secrets, the consequence on secrets without environment protection and the alternative's private
  repository no longer apply: the repository holds no secret, and a release job on GitHub Actions, if one comes back,
  reads its credentials from an environment with required reviewers.
- Points 6, 7 and 8, four consequences and two alternatives are rewritten in place by
  [ADR-0230](0230-releases-built-and-hosted-on-github.md) on 2026-12-05: a pushed `v*` tag builds the release on GitHub
  Actions with the environment `release`'s secrets, its files are assets of its GitHub release, the appcast is the
  branch `appcast` on GitHub Pages behind downloads.osmates.com's 302, each item names its own release, and R2,
  `make publish`, `make announce` and `FIRST_RELEASE` are gone. The amendments of 2026-12-01 and of ADR-0229 on point 8
  no longer apply.
- Point 5 is amended in place on 2026-12-06 by [ADR-0236](0236-welcome-window-asks-the-goal.md) point 11 and
  [ADR-0164](0164-free-pro-and-team-editions.md) point 19: `SUEnableAutomaticChecks` is YES in `OSMates/Info.plist`,
  so an official build checks from its first launch and the welcome turns nothing on, which replaces the amendment by
  ADR-0106; the updater starts once the launch's first read of the edition ends.
- Point 5 and a consequence are amended in place by [ADR-0240](0240-osmatesd-finds-newer-releases.md) on
  2026-12-06: osmatesd reads the feed once a day in a build with the key and tells a newer release once, so updates
  are found while the app is closed too; only the app's Sparkle installs them.
- Point 8 is amended by [ADR-0260](0260-one-machine-on-several-macs.md) on 2026-12-17: the `build` job installs three
  provisioning profiles, the app's, the worker's and osmatesd's, and `release.sh` names a missing one as it names the
  others.
