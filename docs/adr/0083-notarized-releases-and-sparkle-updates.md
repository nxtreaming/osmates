# ADR-0083: A release is signed with Developer ID, notarized once as its disk image, and updates through Sparkle

- Status: accepted. Roadmap RL-01 and the Sparkle part of RL-02; updating while machines run is decided in a later ADR,
  with WE-03's suspension. Point 5 is amended by [ADR-0087](0087-open-source-notices-and-sbom.md): Sparkle's license
  is one of the app's acknowledgments, not a copy in `Resources/Licenses/Sparkle`. Points 6, 7 and 8 are amended by
  ADR-0087: every release has notes, `docs/releases`' text if there is any, then links to its SBOM and WinFsp's source
  (6); the bucket holds both beside the disk image, and `make publish` uploads them (7); `make release` writes the SPDX
  document and puts it and the source beside the disk image, and the workflow keeps the SBOM with its artifacts and
  attests it once the repository is public (8). Point 6 is amended by
  [ADR-0089](0089-the-windows-agent-carries-a-version-resource-and-ships-unsigned.md): after `docs/releases`' text, the
  notes say that the Windows agent is unsigned and link to what that means. Points 3, 6 and 8 are amended by
  [ADR-0092](0092-user-docs-live-in-this-repository-and-osmates-com-publishes-each-releases.md): every release has
  `docs/releases/<version>.md`, and its notes carry the known issues of `docs/guide` (6); `make release` sets the build
  setting `OSMATES_RELEASE_CHANNEL` to its channel (8), and the release checks it as `OSMatesReleaseChannel` in the
  app's and the worker's Info.plist (3); the release workflow skips the build of the version published last and moves
  the branch `site` to the tag (8). The last consequence, that `osmatesd` keeps the earlier build until it restarts, is
  replaced by [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md): an `osmatesd` whose
  bundle was replaced launches nothing, the new app drains it and registers the LaunchAgent again, and the machines come
  back; point 10's drag over a running copy and copies elsewhere are checked there. Amends:
  - the build settings and CI of [ADR-0006](0006-project-structure-and-tooling.md): `CFBundleVersion` is the release
    version, the app's Info.plist file also holds Sparkle's keys, and a tag runs the release workflow;
  - the consequence of [ADR-0019](0019-macos-guest-agent.md) on releases, and point 11 of
    [ADR-0040](0040-guest-agent-updates-itself.md): a release signs the agent's package with Developer ID Installer
    when it builds it, and the package is notarized inside the disk image, not on its own.
  Point 7 is amended by [ADR-0094](0094-a-machines-first-start-on-another-version-saves-it-first.md): no script deletes
  or rewrites a published disk image, so every release stays at its URL.
  Point 5 is amended by
  [ADR-0106](0106-the-first-run-registers-osmatesd-and-makes-a-first-machine-in-one-click.md): Sparkle no longer asks
  at the second launch, and the welcome turns automatic checks on next to the line that says so. ADR-0106 adds to
  point 3 that `make release` checks `LSMinimumSystemVersion` 27.0 in the app and the worker, and amends points 9 and
  10: from a read-only volume there is no Register, only the background service's explanation that says to move
  OSMates, and on the clean Mac the copy in Applications shows the welcome and registers without Register.
  Point 3 is amended by [ADR-0118](0118-every-release-passes-a-nights-soak-of-windows-on-the-engine.md):
  `make release`, beta or not, also refuses a version without a committed, passing soak record of its code.
  Point 8 is amended by [ADR-0127](0127-osmates-goes-on-the-path-through-a-link-and-a-homebrew-cask.md):
  `make release` also writes the Homebrew cask of a release on the default channel, beside `feed/` and not in it, and
  the release workflow commits it to the tap once the tap is set up.
  Points 3 and 8 are amended by [ADR-0126](0126-crash-reports-and-usage-statistics-stay-off-until-the-person-turns-them-on.md):
  `make release` builds the app with `OSMatesReportsURL`, checks it in the built app as it checks Sparkle's keys,
  and fails when `osmatesd`, `osmates` or the worker carries `OSMatesReports`.
  Point 5 is amended by roadmap QA-10 (2026-11-02): Sparkle 2.10.1, pinned exactly, for its fix of an update that
  installed before the app quit when the app's path was NFC-encoded (sparkle-project/Sparkle#2943). Its `LICENSE` is
  unchanged; `Package.resolved` pins the tag's commit `ab7d7129`, whose `Package.swift` names the archive's SHA-256.
  Points 3, 5, 6, 7 and 8 are amended in place by
  [ADR-0154](0154-a-beta-mac-links-to-osmates-com-for-its-gated-updates-and-each-release-is-announced-in-discord.md)
  (2026-11-05): `SUFeedURL` is the build setting `OSMATES_FEED_URL`, which only `make release` sets, and the release
  checks the built app against it (3, 5); an app without a feed never starts its updater, a beta's requests carry its
  Mac's token in `OSMates-Beta-Token`, set before Sparkle starts, a beta build takes the beta channel without Include
  beta versions, and the app drives Sparkle's `SPUUpdater` through the port `SparkleUpdater`, a start Sparkle refuses
  saying why in the Updates pane in place of `SPUStandardUpdaterController`'s alert (5); the
  release reads the published appcast and disk images through R2's S3 API and names the files under `OSMATES_DOWNLOADS`,
  while the beta is private the folder `beta/` of `osmates-downloads` behind osmates.com's gated routes (6, 7); the release needs the R2
  values to build, and the workflow posts the notes to Discord after Publish (8).
- Date: 2026-10-25
- Evidence: `LaunchAgentRegistrationTests`, `scripts/test-appcast.sh` (in `make test`), `UpdatesUITests` (compiled; it
  runs with `make uitest`), `FinderListTests` (the disk image's rows `ReleaseInstall` drags between, as group run 1
  read them on macOS 27); on the development Mac, a Release archive made by `scripts/release.sh`'s steps with the
  team's Developer ID Application and Installer identities, which its checks accepted, and its disk image, which passed
  `hdiutil verify`, was notarized in 82 seconds with no issue, stapled, and passed `stapler validate` and `spctl` as
  `Notarized Developer ID` with the app inside it; the same steps up to the disk image again with the key passed by
  `release.sh` and no `--timestamp` flag of its own, where every Mach-O carried a secure timestamp and the Info.plist
  checks passed; two releases written by `scripts/appcast.sh` to a trial feed with a throwaway key; `actionlint` on
  `.github/workflows/release.yml`. To come: `IntegrationTests.ReleaseInstall.installsOnACleanMac` on a macOS 27
  machine installed from an IPSW, the first release's appcast in the bucket, and
  `IntegrationTests.ReleaseInstall.updatesThroughSparkle` once the feed has a second release. Roadmap QA-10:
  `SBOMBuilderTests.linksAreStaticOrDynamic` expects Sparkle's purl at 2.10.1;
  `IntegrationTests.Acknowledgments.everyFrameworkInTheBundleIsAComponent` compares each embedded framework's
  `CFBundleShortVersionString` with its component's version; the app of `make build` embeds `Sparkle.framework` 2.10.1
  and its SPDX document gives `SPDXRef-Component-sparkle` 2.10.1.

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

The owner decided (2026-10-25): each beta is `0.N.0` counting up from 0.1.0, fixes `0.N.P`, 1.0.0 at M8, with
`MARKETING_VERSION` as the source and `CFBundleVersion` equal to it; downloads and the appcast on Cloudflare R2 at
`https://downloads.osmates.com`, with Sparkle's deltas; the stricter feed checks and Sparkle's defaults; one
notarization of the disk image, with a clean Mac's offline check to decide whether the app needs its own; a tag that
builds and publishes, with repository secrets while the repository is private.

## Decision

1. **Version.** `MARKETING_VERSION` in `Configs/Shared.xcconfig` is the release's version, three integers, and
   `CURRENT_PROJECT_VERSION` is `$(MARKETING_VERSION)`, so `CFBundleVersion` is the same. A release's tag is
   `v<version>`, or `v<version>-beta.<n>` for Sparkle's `beta` channel. A version is published once, on one channel: a
   release whose version is not newer than every item in the appcast is refused before it builds.
2. **Signing.** `scripts/release.sh` archives the `OSMates` scheme in Release with manual signing by the team's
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
5. **Sparkle.** Sparkle 2.10.0, pinned exactly, as a package of the app target only. `OSMates/Info.plist` has
   `SUFeedURL` from the build setting `OSMATES_FEED_URL`, `SUPublicEDKey` from the build setting
   `SPARKLE_PUBLIC_ED_KEY`, `SUVerifyUpdateBeforeExtraction` and `SURequireSignedFeed`. Only `scripts/release.sh` sets
   the settings, the key to the public key it holds and the feed to `make release`'s, and an app without both never
   starts its updater: every other build, in
   Debug or Release, Xcode's Profile action too, runs from a build folder, which a person updates by building. Sparkle's
   `LICENSE`, with the licenses of the code it carries, such as bsdiff's, which a binary has to reproduce, is in
   `ThirdParty/sparkle`, and the app carries it as `Resources/Licenses/Sparkle/LICENSE`. The updater starts once the app
   has finished a launch with windows, so `--register-daemon` and `--unregister-daemon` are not launches to Sparkle. The
   app makes `SPUUpdater` with Sparkle's standard user driver, as `SPUStandardUpdaterController` does, and
   `SoftwareUpdater` drives it through the port `SparkleUpdater`, which the app's `StandardSparkleUpdater` implements
   by forwarding each member to `SPUUpdater`; a start Sparkle refuses, which only a release built wrong meets, says Sparkle's reason in the Updates pane
   in place of the controller's alert (ADR-0154). Its own defaults stand. OSMates > Check for Updates… comes after About, disabled while Sparkle cannot check. Settings has
   an Updates pane with Sparkle's two settings, the automatic download disabled when Sparkle does not allow it, Include
   beta versions (the app's default `includesBetaVersions`, which adds `beta` to the allowed channels and resets
   Sparkle's cycle; a beta build allows `beta` without it), the last check and Check Now; in a build without a key it
   is disabled and says why. A beta's requests carry its Mac's token in `OSMates-Beta-Token` (ADR-0154).
6. **Appcast.** `scripts/appcast.sh` fetches the published appcast from the bucket, through R2's S3 API, into the
   folder `generate_appcast` works in, and refuses a version that is not newer or whose disk image the bucket has.
   Without a published appcast it goes on only with `FIRST_RELEASE=1`, since a missing feed is also a bucket that is
   not set up, whose one-item feed would replace the real one. `generate_appcast` signs again everything in its folder,
   so before it runs the fetched appcast has to pass `sign_update --verify`, and each disk image its items name, taken
   from the bucket for the deltas, has to match its item's EdDSA signature. The items name the files under
   `OSMATES_DOWNLOADS`. Then it adds the release
   with `generate_appcast`, `--channel beta` for a beta, the EdDSA key from the login keychain's account `osmates` or
   `SPARKLE_PRIVATE_KEY` on standard input, and `docs/releases/<version>.md`, committed with the release, as its notes
   when there is one. Then it checks the new item's URL, length, EdDSA signature, versions, `minimumSystemVersion` 27.0
   and channel, that it is the newest of its channel, that the other channel's newest item is still there, and the
   feed's signature with `sign_update --verify`. Sparkle writes no `hardwareRequirements` for macOS 27, which only Apple
   silicon runs.
7. **Hosting.** An R2 bucket holds `appcast.xml`, every `OSMates-<version>.dmg` and the deltas, in one folder. While the
   beta is private they sit in its folder `beta/` (`R2_FOLDER`), which osmates.com's Worker serves at `https://osmates.com/beta/appcast.xml` and
   `https://osmates.com/beta/files/` to a tester's Mac or browser alone (ADR-0154). `scripts/publish.sh` uploads with
   the AWS CLI to R2's S3 API: the disk images and deltas the bucket does not have yet, each with its SHA-256 as
   metadata and cached for a year, then `appcast.xml`, cached for five minutes, so no item names a file that is missing.
   A published file is never written again: one the bucket has with another SHA-256 stops the publish, since the appcast
   describes the local file, and the release needs a new version.
8. **One way to release.** `make release VERSION=<version> [CHANNEL=beta]` runs `scripts/release.sh` and
   `make publish VERSION=<version>` runs `scripts/publish.sh`, on a Mac with the identities in the login keychain, the
   notarytool profile `osmates-notary` and the Sparkle key, or in `.github/workflows/release.yml`. That workflow runs on
   a `v*` tag of a commit on `main`, imports one `.p12` with both identities into a keychain of its own, writes the
   notary API key to a file, runs the same two targets with repository secrets, then `make announce` (ADR-0154), keeps
   the dSYMs, the notary log and the appcast as artifacts, and deletes the keychain. Before it builds, `release.sh`
   checks that the tree is committed and that the folders the build reads hold no file outside the commit, and names
   every credential that is missing: an identity, the private key, the notary credentials, the bucket's R2 values. It
   takes `SPARKLE_PRIVATE_KEY` and the R2 values out of the environment of the build, whose scripts include the build
   scripts of the agent's dependencies, and hands them to `appcast.sh` alone.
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
    Dragging a new copy over a running old one and copies elsewhere leaving `osmatesd` alone are checked with the
    later item that updates while machines run.

Not chosen:

- The tag's version, with the commit count as `CFBundleVersion`: two numbers, and betas of one version that look alike.
- GitHub Pages and GitHub Releases: R2 keeps the earlier disk images that Sparkle's deltas are made from, and the
  repository is private.
- Notarizing the app, then the disk image, which Apple's guide does not ask for. It stays the fallback of point 4.
- Stapling the agent's package, which changes the app's seal.
- The key in every build, or in every Release build, Xcode's Profile action among them: either would offer releases to
  a build folder and ask Sparkle's question in UI tests.
- Release notes from an environment variable, which a release by tag cannot set.
- `wrangler` for the upload: the S3 API needs only R2's keys, the same on a Mac and in CI.
- Keeping every item in the appcast: a client needs only the newest, and deltas cover the three before it.
- Xcode's upload at export: `notarytool` is Apple's tool for a scripted build.

## Consequences

- A downloaded release opens with Gatekeeper's question once it is in Applications. Opened on the disk image, or as a
  copy Gatekeeper translocated, it asks to be moved first.
- A release needs the team's Developer ID Application and Installer identities, a team API key for `notarytool`, the
  EdDSA key and R2's keys. After a lost EdDSA key, Sparkle 2.10.0 refuses a feed signed with a new one for 20 days from
  the first failed check (its default `SUSignedFeedFailureExpirationInterval`, which the app does not set). Then it
  offers the update without automatic install or release notes, and takes the disk image only because it carries the
  team's Developer ID signature (point 4), which `SUVerifyUpdateBeforeExtraction` falls back on for a full update.
- A version is published once: after a publish that failed with a disk image uploaded, a release made again needs a
  new `MARKETING_VERSION`. The first release needs `FIRST_RELEASE=1`.
- Every release is built with the network: the timestamps, the notary service and the published appcast.
- The macOS agent's signature carries its time, so a release built afresh, as in CI, changes the agent's build, and
  macOS guests replace their agent once per release (ADR-0040).
- Only a build `make release` made checks for updates; any other's Updates pane says it does not.
- Updates are found only while the app runs.
- Each release downloads the disk images of the appcast's items, at most three per channel, for the deltas.
- The secrets are repository secrets with no environment protection while the repository is private.
- What an update does to running machines is the later ADR's. Until then, Sparkle replaces the bundle under a running
  `osmatesd`, which keeps the old build until it restarts, at logout or with Unregister and Register. Meanwhile the
  machines it starts run the new bundle's worker, and the relaunched app talks to the old daemon, so a release that
  changes the messages between them fails until `osmatesd` restarts.
