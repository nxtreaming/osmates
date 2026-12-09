# Release OSMates

A release is a signed tag of `main`. GitHub Actions builds, signs and notarizes the app from the tag, attests every
file it publishes, publishes them as a GitHub release and its update in the appcast, and announces it
([ADR-0230](../adr/0230-releases-built-and-hosted-on-github.md)).

## Version and notes

A release's version is `MARKETING_VERSION` in `Configs/Shared.xcconfig`: each beta is `0.N.0`, counting up from 0.1.0,
a fix `0.N.P`, and 1.0.0 is the first stable release. `CFBundleVersion` is the same number, which Sparkle compares, and
a version is published once ([ADR-0083](../adr/0083-notarized-releases-and-sparkle-updates.md)). Set it in the
release's pull request, with the update's notes in `docs/releases/<version>.md`: no title, and only the Keep a Changelog
headings that apply, as `## Added`, `## Changed`, `## Deprecated`, `## Removed`, `## Fixed` and `## Security`, and links
that are absolute URLs. The release refuses a version without its notes. Sparkle and the GitHub release show them, then
Known issues, the sections of `guide/known-issues.md` in [osmates/docs](https://github.com/osmates/docs) with their
links made absolute, among them the unsigned Windows agent's, which links
`https://osmates.com/docs/windows-guest-agent`
([ADR-0089](../adr/0089-windows-agent-versioning-and-signing.md) point 4), then links to its SBOM and to the source of
what it carries under the GPL, assets of the same release
([ADR-0087](../adr/0087-open-source-notices-and-sbom.md)), then the release before it on its channel, in its own
release, and the guide's way back to it
([ADR-0094](../adr/0094-snapshots-before-machine-version-changes.md)).

The tag's message names the commit of osmates/docs whose known issues the notes carry
([ADR-0214](../adr/0214-user-guide-in-its-own-repository.md)). `make tag` takes the commit `main` of osmates/docs is on,
or the one `OSMATES_DOCS_COMMIT` names. The release reads `guide/known-issues.md` at that commit through `gh`, or from
a checkout of osmates/docs that `OSMATES_DOCS` names, and writes the commit to `docs.json`.

## Make a release

A release of the default channel is soaked before its tag, and a beta is not soaked
([Release soak](#release-soak)).

1. Open the release's pull request with `MARKETING_VERSION` and `docs/releases/<version>.md`. A release of the default
   channel also carries the soak's record, and from the soak's start until the merge, nothing that changes code merges
   into `main`.
2. Merge it. From a checkout of `main` at `origin/main` with no changes, tag the merge commit:

   ```sh
   make tag TAG=v0.3.0-beta.1      # a beta: v<version>-beta.<n>
   make tag TAG=v1.0.0             # a release of the default channel, from 1.0.0
   ```

   `make tag` checks what needs no build: the tag's form against `MARKETING_VERSION`, with only the beta form below
   1.0.0, the notes, the soak record, a version newer than every item of the appcast and on no GitHub release, and for
   the official app the pricing and the association of [Release checks](#release-checks). Then it makes a signed,
   annotated tag with the message `OSMates <version>` and `Known issues: osmates/docs@<commit>`, pushes it, and prints
   where to follow the run. The tag ruleset "release tags" lets only the repository's admins create, move or delete a
   `v*` tag.
3. Follow the run with `gh run watch -R osmates/osmates`. A release takes about two hours.
4. When the `site` job printed a `git push`, run it. Then update osmates.com's docs pin to the tag and deploy it the
   same day. Until that deploy, a page new in the release returns 404; the release notes include known issues in full.

## The release job

`.github/workflows/release.yml` runs on a pushed `v*` tag, one release at a time. Its jobs:

- **build**, on GitHub's `xcode-27` runner with Xcode 27.1, in the environment `release`, for up to 4 hours:
  1. stops when a secret of the environment is missing, and names it, or when `DSYM_RECIPIENT` in `release.yml` is no
     age public key;
  2. checks out the tag with its whole history, then `release.sh check-tag`: the tag is annotated and verified by
     GitHub, is `v<version>` or `v<version>-beta.<n>` with `MARKETING_VERSION`'s version, only the beta form below
     1.0.0, is on `main`, names a commit on `main` of osmates/docs, and has no published release;
  3. installs its tools and Rust's pinned toolchain, and builds libtpms and the GPU renderer from source, with no cache;
  4. only then checks out `Packages/OSMatesEdition/Pro` at the commit the tag records, with a read-only deploy key of
     osmates/pro, installs the two provisioning profiles, makes a keychain file with the Developer ID identities, and
     writes the notary key to a file;
  5. `release.sh build <tag>`: the [release checks](#release-checks), the archive, the disk image, notarization, the
     SBOM and the notes. xcodebuild's output goes to a file on the runner and the log shows its errors alone, so the
     private package's source stays out of a public log;
  6. `release.sh feed <tag>`, the only step with Sparkle's key: the [appcast](#appcast);
  7. `release.sh dsyms <tag>`: encrypts the dSYMs with age to the public key in `release.yml`, whose private half stays
     on the release Mac in `~/.osmates-secrets/dsym.agekey`;
  8. keeps what `publish` needs as an artifact for a day, and removes the keychain, the key and the profiles.
- **attest**, on `ubuntu-latest` with `id-token: write`, `attestations: write` and no secret, before any file is
  public: with `actions/attest`, the build's provenance of every asset and `appcast.xml`, then the SBOM's attestation
  for the disk image and its deltas ([Check a release's files](#check-a-releases-files)). It's a job of its own because
  any step of a job with `id-token: write` can ask for the token that signs, and `build` runs third-party build
  scripts.
- **publish**, after `attest`, with `contents: write` and no secret: creates the GitHub release as a draft, uploads the
  assets, checks each asset's digest against its SHA-256, publishes the release and checks that each file's download
  address answers with its size, with no credential.
  Only then it commits `appcast.xml` to the branch `appcast`, if the branch still has the feed the build read, asks
  GitHub Pages to build it, and waits until `https://downloads.osmates.com/appcast.xml` serves it. No feed names a file
  before its release is public.
- **site**: fast-forwards the branch `site`, which osmates.com publishes the reference and release notes from, to the
  tag's commit with `GITHUB_TOKEN` ([ADR-0092](../adr/0092-publishing-docs-with-each-release.md)). The branch's
  ruleset refuses its deletion and any move that is not a fast-forward to everyone but the repository's admins.
  GitHub refuses `GITHUB_TOKEN` a move across a change to `.github/workflows`, and the ruleset refuses it a move past a
  docs fix cherry-picked onto `site` since the last release. The job then fails and prints the
  `git push --force origin <tag>^{commit}:refs/heads/site` for an admin to run.
- **announce**, in the environment `release`: posts to `#osmates-releases` ([Announcements](#announcements)).

### Dry run

To see what a tag would do without making one, run Release by hand on `main`:

```sh
gh workflow run release.yml -R osmates/osmates -f tag=v0.3.0-beta.1
```

It runs in no environment, so no secret exists in it, and it attests and uploads nothing. It builds without the
private package, signed ad hoc rather than with the Developer ID and not notarized, writes the SBOM and the notes, and
writes an appcast signed with a throwaway key from the one on the branch `appcast`. A check that would refuse the
release, such as the soak record, the version or the notes, is listed in the job's summary, and the job fails at its
end after everything else has run.

### When a run fails

- Before `publish`, no file is public. Fix it on `main`, delete the tag with `git push origin :refs/tags/<tag>`, and
  run `make tag` again on the new commit. A release of the default channel needs a new soak for a change to code
  outside `scripts/release`; a beta needs none. If `attest` passed, its attestations of the unpublished files stay.
- When `attest`, `publish`, `site` or `announce` failed, use Re-run failed jobs. `attest` only adds attestations, and
  each later part passes when it is done already: a published release with the same digests, a feed that serves the
  new bytes, `site` at the commit. The artifact lasts a day; after that, delete the tag and push it again.
- A published release never changes: GitHub releases are immutable here. A release whose files differ from a new
  build's stops, and the next release needs a new `MARKETING_VERSION`.

## Where releases live

| What | Where |
| --- | --- |
| Disk image, deltas, SBOM, source archives, encrypted dSYMs | assets of the tag's GitHub release, `https://github.com/osmates/osmates/releases/download/<tag>/<file>` |
| Notes | the GitHub release's text, and the appcast item's description |
| Appcast | `appcast.xml` on the branch `appcast`, which GitHub Pages serves at `https://osmates.github.io/osmates/appcast.xml` |
| Every build's `SUFeedURL` | `https://downloads.osmates.com/appcast.xml`, a 302 to the Pages address |

A beta's release is a prerelease, and from 1.0.0 the newest release of the default channel is the latest.

downloads.osmates.com has no server. Redirect rules of the Cloudflare zone `osmates.com` answer for it, in this order:

| Request | Answer |
| --- | --- |
| `/OSMates-0.1.0.dmg`, `/OSMates-0.1.0.spdx.json` | 301 to the same name in the release `v0.1.0-beta.1` |
| `/OSMates-0.2.0.dmg`, `/OSMates-0.2.0.spdx.json`, `/OSMates0.2.0-0.1.0.delta`, `/winfsp-2.1-source.tar.gz`, `/kvm-guest-drivers-windows-mm322-source.tar.gz` | 301 to the same name in the release `v0.2.0-beta.1` |
| `/appcast.xml` | 302 to `https://osmates.github.io/osmates/appcast.xml` |
| anything else | 302 to `https://osmates.com/download` |

The rules stay for good: OSMates 0.1.0 and 0.2.0 read the feed there, and their notes and SBOMs name those files.
OSMates 0.1.0's own addresses, `https://osmates.com/beta/appcast.xml` and `https://osmates.com/beta/files/<name>`,
answer a 301 to the same names on downloads.osmates.com from osmates.com. No release adds a file under
downloads.osmates.com: every appcast item names its files in its own release. Sparkle follows the redirects and checks
the feed's signature and each archive's over their bytes, not their address
([ADR-0216](../adr/0216-one-public-appcast-for-both-channels.md)).

### Check a release's files

Each file a release publishes has attestations that `gh` finds by the file's SHA-256. `gh attestation verify` needs
`gh auth login`, with any account.

| Attestation | Made by | Covers | Check |
| --- | --- | --- | --- |
| Build provenance | `attest` | every asset and `appcast.xml` | `gh attestation verify <file> -R osmates/osmates` |
| SBOM | `attest` | the disk image and its deltas | the same, with `--predicate-type https://spdx.dev/Document/v2.3` |
| Release | GitHub, when the release is published | every asset | `gh release verify-asset <tag> <file> -R osmates/osmates` |

The provenance names the run of `release.yml` and the tag's commit that built the file. Add
`--signer-workflow osmates/osmates/.github/workflows/release.yml` to accept `release.yml`'s attestations alone, and
`--source-ref refs/tags/<tag>` to accept one tag's. `appcast.xml` checks against the feed Pages serves until the next
release writes another. Releases up to 0.3.1 have no provenance or SBOM attestation.

After a release, check its disk image once, as downloaded from the release:

```sh
gh release download <tag> -R osmates/osmates -p 'OSMates-*.dmg'
gh attestation verify OSMates-<version>.dmg -R osmates/osmates \
  --signer-workflow osmates/osmates/.github/workflows/release.yml --source-ref refs/tags/<tag>
```

## Channels

Every build's `SUFeedURL` is `https://downloads.osmates.com/appcast.xml`, a literal in `OSMates/Info.plist`. That one
feed carries both channels: a beta's item has `<sparkle:channel>beta</sparkle:channel>`, and a release of the default
channel's has none. Until 1.0.0 it holds betas only. Only a release's build has Sparkle's key, and the updater starts
only with it, so no other build checks for updates. The release stops unless `SUFeedURL` is that address, in
`OSMates/Info.plist` before the build and in the built app after it.

Settings > Updates has Include beta versions, on by default in a beta's build and off otherwise; while it is on,
Sparkle takes the `beta` channel too. Anyone can download a build of either channel from `https://osmates.com/download`,
which offers the newest release, or the newest beta while there is none, and from the releases on GitHub.

A build before 1.0.0, or one released from a beta tag, is a beta: About says so beside its version, and Help > Known
Issues links what it lacks ([ADR-0155](../adr/0155-library-window-and-shared-engine.md)). The tag's channel sets the
build setting `OSMATES_RELEASE_CHANNEL`, which the app's and the worker's Info.plist carry as `OSMatesReleaseChannel`
and the release checks ([ADR-0092](../adr/0092-publishing-docs-with-each-release.md)). A release also sets
`OSMATES_REPORTS_URL`, which the app's Info.plist carries as `OSMatesReportsURL`, and checks that only the app's binary
carries `OSMatesReports`, not the other programs or the framework they share
([ADR-0126](../adr/0126-optional-crash-reports-and-usage-statistics.md)).

## Release checks

The release first checks the tag, that the tree is committed, with no untracked file in the folders the build reads, the
soak records of `docs/soak/<version>`, one of which must vouch for the release's code unless it is a beta with none
([Release soak](#release-soak)), and that every credential is there, and names any that is not. The archive resolves
packages only from the committed `Package.resolved`, and the release stops if the tree changed during the build. Before
anything is notarized it builds `osmates-sbom` and fetches the source archives and `pyspdxtools` 0.8.5 into
`.build/sbom`, with its dependencies, each pinned by SHA-256 in `scripts/build/spdx-tools-requirements.txt`; they need
CPython 3.10 to 3.14 on the `PATH` (`brew install python@3.14`). After stapling it writes `OSMates-<version>.spdx.json`
for the app in the DMG, which `pyspdxtools` validates, and stages it and each source archive it names as assets of the
release.

A release of the default channel, a beta from 1.0.0, and a beta before 1.0.0 whose checkout has the private package are
the official app ([ADR-0164](../adr/0164-free-pro-and-team-editions.md)), which follows the editions through its
account. The release job always checks out the private package, so every release it builds is the official app. Only
a beta before 1.0.0 may leave the private package out, and then gives everyone everything. Before building, the
official app stops unless:

- `Packages/OSMatesEdition/Pro` is a submodule the commit records, checked out at that commit with no changes;
- `ThirdParty/virtio-win/component.json` names viofs' source commit, which goes into the release with WinFsp's, as the
  app hands WinFsp on under plain GPLv3;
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
  its modules in `CORE_MODULES`. Each program loads it through exactly the rpaths `PROGRAMS` gives it, loads nothing
  else outside `/System` and `/usr/lib` but Sparkle in the app, and defines none of the framework's modules, by their
  names and their classes, which would then run as two copies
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
([ADR-0077](../adr/0077-agent-permissions-approvals-and-leases.md) point 8). Its archive alone sets
`OSMATES_APP_PROFILE` to the profile and `OSMATES_APP_ENTITLEMENTS` to `OSMates/OSMatesOfficial.entitlements`, and its
export maps `com.osmates.OSMates` to the profile. A beta built without the private package must carry neither. No other
bundle may carry a profile.

## Appcast

`release.sh build` reads `appcast.xml` from the branch `appcast` with git and records its blob, which `publish` replaces
only while the branch still has it, and lists the published GitHub releases. The release refuses a version that isn't
newer than every item, and a tag or disk image that a published GitHub release already has. In `release.sh feed`,
before `generate_appcast` signs everything in its folder again, the fetched feed has to pass `sign_update --verify`, and
each disk image its items name, downloaded from its enclosure, has to have its item's length and EdDSA signature.
`generate_appcast` then adds the release under the tag's download address, with `--channel beta` for a beta, makes
deltas from the earlier disk images and takes the notes as the item's description. It gives that one address to every
item whose disk image is in its folder, so `appcast.sh` then points each item's enclosure and deltas at the GitHub
release that holds them, signs the feed again with `sign_update`, and checks it: the new item, that every other item's
files keep the lengths and signatures of the published feed and answer in their own release, and the feed's signature
([ADR-0083](../adr/0083-notarized-releases-and-sparkle-updates.md) point 6). Each item is dated with its release
commit's date, which Pro's year of updates compares ([ADR-0164](../adr/0164-free-pro-and-team-editions.md)).

To roll the feed back, commit an earlier `appcast.xml` from the branch's history to `appcast`: its signature still
verifies, and Pages serves it within ten minutes. Sparkle never offers a Mac a version older than the one it runs.

## Disk image

The release lays out the DMG with dmgbuild 2.0.0: OSMates.app and a link to Applications at fixed places on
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

## Credentials

The release job's credentials are secrets of the environment `release` of osmates/osmates, whose deployment policy
admits only tags matching `v*`, with no reviewer. The repository holds no secret.

| Secret | Holds |
| --- | --- |
| `PRO_DEPLOY_KEY` | the private half of a read-only deploy key of osmates/pro |
| `DEVELOPER_ID_P12`, `DEVELOPER_ID_P12_PASSWORD` | the team's Developer ID Application and Developer ID Installer identities with their keys, as a base64 `.p12`, and its password |
| `NOTARY_API_KEY_P8`, `NOTARY_API_KEY_ID`, `NOTARY_API_ISSUER_ID` | a team API key of App Store Connect for `notarytool`, its ID and the team's issuer ID |
| `APP_PROVISIONING_PROFILE` | the official app's Developer ID profile `OSMates Developer ID`, base64 |
| `WORKER_PROVISIONING_PROFILE` | the worker's Developer ID profile `OSMates Worker Developer ID`, base64 |
| `SPARKLE_PRIVATE_KEY` | Sparkle's EdDSA private key, as `generate_keys -x` writes it |
| `DISCORD_RELEASES_WEBHOOK` | the webhook URL of `#osmates-releases` |

Set a secret with `gh secret set <name> --env release -R osmates/osmates`, the value on standard input, never on the
command line. The job checks that all ten are set before anything long runs.

What they hold, and the same credentials on a Mac that runs `make release`:

- The team's Developer ID Application and Developer ID Installer identities. Only the team's Account Holder makes them;
  choose the G2 Sub-CA, since a certificate of the previous one expires in February 2027. On a Mac they are in the
  login keychain. Export both, and nothing else, to the `.p12`.
- A team API key from App Store Connect (Users and Access, Integrations, Team Keys) with the Developer role. On a Mac,
  `notarytool`'s keychain profile `osmates-notary`:
  `xcrun notarytool store-credentials osmates-notary --key AuthKey_<id>.p8 --key-id <id> --issuer <issuer>`.
- The worker's Developer ID provisioning profile `OSMates Worker Developer ID`, which authorizes its USB entitlement
  ([ADR-0191](../adr/0191-usb-devices-of-the-mac-in-virtualization-machines.md)). Make it on the developer portal's
  Profiles page as a Developer ID profile for the App ID `com.osmates.OSMates.Worker`, with its USB accessory and
  Enhanced Security capabilities and the Developer ID Application certificate of the `.p12`. The release stops when it
  is missing, expired or for another team, App ID or certificate, when it lacks the entitlement or Enhanced
  Security's, which Xcode asks of a profile for a target that claims them, or when two installed profiles have the name.
- The official app's Developer ID provisioning profile `OSMates Developer ID`, which authorizes its associated domains
  ([ADR-0212](../adr/0212-account-sign-in-and-entitlements.md)). Make it the same way for the App ID
  `com.osmates.OSMates`, with its Associated Domains and Enhanced Security capabilities. The release checks it as it
  checks the worker's, with the domains in place of the USB entitlement. On a Mac, both profiles are in
  `~/Library/Developer/Xcode/UserData/Provisioning Profiles`, which the job fills from the two secrets. Keep them out of
  the repository.
- Sparkle's EdDSA key, whose public key `scripts/release/release.sh` holds and passes to the release's archive alone.
  On a Mac it is in the login keychain under the account `osmates`; Sparkle's tools are in
  `.build/xcode/SourcePackages/artifacts/sparkle/Sparkle/bin` after a build, where `generate_keys --account osmates -p`
  prints the public key and `-x <file>` exports the private one. macOS may ask once whether `generate_appcast` and
  `sign_update` may use the key.
- The deploy key gives the job read access to osmates/pro and nothing else.

Make a profile again when it expires or its certificate changes, and the `.p12` when a certificate is renewed, then set
the secret again. The dSYMs' age key is no secret of the environment: its public half is in `release.yml`, and its
private half stays on the release Mac in `~/.osmates-secrets/dsym.agekey`, which decrypts a release's
`OSMates-<version>-dSYMs.zip.age` with `age -d -i ~/.osmates-secrets/dsym.agekey`. Without it, no release's dSYMs can
be read.

## Announcements

`announce` posts to `#osmates-releases` on Discord as OSMates, through `DISCORD_RELEASES_WEBHOOK`: a line naming the
version, then one embed with `docs/releases/<version>.md`, cut before a heading to fit Discord's 4,096 characters,
"Full notes in the update window." and a link to the tag's GitHub release, with no mentions. The URL reaches `curl`
only through a config on a pipe. A post Discord refuses fails `announce` alone and leaves the release published; re-run
the job.

`make test` runs the release scripts without the network: `scripts/test/test-announce.sh` checks the message and the
post against `scripts/test/fakes/curl`; `scripts/test/test-release.sh` and `scripts/test/test-appcast.sh` check the
tag, the addresses, the releases on GitHub and the branch `appcast` against `scripts/test/fakes/gh` and
`scripts/test/fakes/curl`; and `test-appcast.sh` adds a release of either channel to a feed of the other with
`scripts/test/fakes/sparkle` and checks that each item names its own release.

A release needs the network for timestamps and notarization. It downloads the appcast's disk images so Sparkle can
build delta updates.

## Build on a Mac

`make release TAG=<tag>` runs `release.sh build` and `release.sh feed` on a Mac with the credentials above in its login
keychain and profile folder, into `.build/release/publish`, and publishes nothing. It is the code the job runs, to look
at a build before a tag. The tag must exist in the checkout.

If GitHub Actions can't run a release, publish that build with the same script and your own `gh`, after the tag is
pushed and its run cancelled:

```sh
gh run cancel <the tag's run> -R osmates/osmates
make release TAG=<tag>
scripts/release/publish.sh release <tag> .build/release/publish
scripts/release/publish.sh appcast <tag> .build/release/publish
scripts/release/publish.sh site <tag>
scripts/release/announce.sh <tag>      # with DISCORD_RELEASES_WEBHOOK set
```

## Check on the previous macOS

OSMates supports the current macOS and the previous one, from 26.4
([ADR-0221](../adr/0221-current-and-previous-macos.md)). No Mac on macOS 26 is kept for releases, and neither
Virtualization nor Hypervisor runs inside a macOS machine or on a hosted runner. macOS 26 is checked four ways:

- CI's macOS 26 job runs the host-side tests on GitHub's `macos-26` runner, macOS 26.7.2, for every pull request and
  push to `main`: disk images through `diskutil` and `hdiutil`, ISO, UDF and WIM files, the import readers, seed images
  and the private mount folder. It also opens the Debug app there to its library window
  ([ADR-0247](../adr/0247-host-tests-on-macos-26-in-ci.md), [CI checks](testing.md#ci-checks)).
- The release checks the floor in the built app: both plists, `vtool`, `lipo`, and the weak loads of
  AccessoryAccess and DiskImageKit ([Release checks](#release-checks)).
- Unit tests inject a `HostMacOS` of 26.4 into every gate and swap.
- This checklist runs a Debug `osmatesd` on the release Mac, on macOS 27, that takes the Mac for one on macOS 26.4. It
  hands that version to the app, the command line, MCP and each worker, so their gates, the engine's processor
  registers and the worker's sound calls take macOS 26's paths.

A swap that a process picks by its own macOS keeps macOS 27's call in this checklist: hang reports, the setup
assistant's session, a remote view's decoder, a clipboard image's reader and Shortcuts' execution targets. Only unit
tests take their older calls. The release soak runs on the release Mac's macOS alone, with no soak on macOS 26
([Release soak](guest-tests.md#release-soak)). What only macOS 26 itself can show beyond the CI job is listed below,
and testers on macOS 26 report it.

### Run the checklist

Build Debug from the release commit, register its `osmatesd`, then set the version and restart `osmatesd`:

```sh
defaults write com.osmates.OSMates.Daemon TestMacOSVersion 26.4
```

Use throwaway machines and clones, one at a time. Step 6 sets `26.5` and `26.6` the same way. Delete the default and
restart `osmatesd` at the end. Write down what fails, and fix it or name it in the release's known issues.

1. **Gated features say why.** The machine window's USB menu and Machine Settings > USB, New Machine's 3D row for a
   server on Apple Virtualization and its Secure Boot row, Machine Settings' 3D and Secure Boot notes, New Machine for
   macOS, and the command line's and MCP's refusals of `--3d` on Apple Virtualization, `--secure-boot` there,
   `macos-xcode` and a USB attach each say it needs macOS 27 or later. Usage's Guest CPU reads "Needs macOS 27 or
   later".
2. **Linux desktops.** Create Ubuntu 26.04 LTS Desktop, Debian 13 Desktop and Omarchy from New Machine. Each runs on
   the OSMates engine with 3D on: `eglinfo -B` names `virgl`, the window draws at its size, sound plays and the
   microphone records, and suspend is refused. With Apple Virtualization chosen, the 3D switch is off with the reason
   and "The OSMates engine has it."
3. **Linux on Apple Virtualization.** Create Debian 13. Check the network, shares, saving and restoring memory with
   shares, suspend and resume, a snapshot with memory, a clone, Rosetta for Linux, and nested virtualization on an M3
   or later.
4. **Windows on the engine.** On a clone of the Windows base: the network, the network access policies, a named
   host-only and a shared network, Windows 3D with DXVK and vkd3d-proton reporting tiled resources tier 1, the TPM,
   sound in and out, and suspend and resume.
5. **Machines from macOS 27.** Suspend a Windows clone with the default unset, then set it and restart `osmatesd`: the
   clone starts from its disk when its saved memory holds a macOS 27 register or a pending SError. A Linux machine on
   Apple Virtualization with 3D on starts on the 2D display and says why; one with Secure Boot on is refused until it's
   off.
6. **macOS restore images.** At 26.4 and 26.5, New Machine refuses Apple's newest macOS 27 image with the 26.6 note
   before its download, and an IPSW of macOS 27 once read. At 26.6 it offers it, through Setup Assistant.
7. **Interface.** New Machine and Machine Settings for a desktop and a server, in light and dark.

### What stays unverified on macOS 26

The CI job runs macOS 26.7.2's own tools and file systems, but no machine, no signed build and no macOS earlier than
26.7.2. Until testers' reports cover them, these are unverified:

- Install and launch of the signed app: LaunchServices' refusal on 26.3, Gatekeeper, `SMAppService` and the background
  item prompt. The job opens only the unsigned Debug build, with no `osmatesd`.
- `osmatesd`, `osmates` and `osmates-remoted` as `arm64e` alone on 26.4
  ([ADR-0220](../adr/0220-shared-framework-and-arm64e-helpers.md)), as a Debug build is `arm64`, and the
  hardened-process entitlements as 26.4 applies them ([ADR-0181](../adr/0181-enhanced-security-for-mac-programs.md)).
- macOS 26's Virtualization, Hypervisor, vmnet and Metal: their devices, the network's start and stop, loopback
  isolation, the network sharing service, disk punch and flock, Rosetta for Linux's install state, and KosmicKrisp's
  sparse placement on 26.4's Metal.
- The swaps' older calls as macOS 26 implements them. Hang reports through `MXMetricManager`, the setup assistant's
  older session call, a remote view's decoder on the renderer's own queue and a clipboard image's reader by its PNG
  signature don't run in this checklist at all.
- A macOS 27 machine on 26.6, which Virtualization decides.
- What 26.4 to 26.6 do differently from 26.7.2, where the job runs.
- macOS 26's own look of the windows.
- Sparkle offering an update to a Mac on 26.4, and from 1.0 the Homebrew cask on 26.

### Reports from macOS 26

- A release's notes say what is checked on macOS 26 and ask testers on 26 to report what fails, for instance: "On
  macOS 26, disk images, installer ISOs and imports are tested on 26.7.2, and machines are checked on macOS 27 only, so
  [report](https://osmates.com/docs/report-a-problem) what fails on macOS 26."
- Testers on macOS 26 post in `#osmates-feedback`, as [Report a problem](https://osmates.com/docs/report-a-problem)
  explains, with the version About This Mac shows.
- Crash reports, when a tester turns them on, carry the macOS version
  ([ADR-0126](../adr/0126-optional-crash-reports-and-usage-statistics.md)).
- A problem seen on 26 only is fixed, or named in the next release's known issues. A report that an item above works
  on 26 takes it off the list, with the tester's version.

## Release soak

[Release soak](guest-tests.md#release-soak) has how the soak runs. A release of the default channel, from 1.0.0 and fix
releases included, is soaked before its tag, and a beta, every release before 1.0.0 among them, is not soaked
([ADR-0118](../adr/0118-windows-overnight-soak-before-release.md) point 17).

The release, in `make tag`, the job or `make release`, reads the records of `docs/soak/<version>`. A record vouches for
the release when it is committed, passed, ran in full on a Release build of a tree with no changes in its code, was
made on the major of the macOS SDK the release builds with, the current macOS, and names a commit whose code is the
release's. The soak never runs `scripts/release`, so the release scripts, notes, known issues and records may change
after it. The job checks out the tag's whole history for that comparison.

- A release of the default channel stops without a record that vouches for it. Commit the record with the release's
  pull request. From the soak's start until that merge, nothing that changes code merges into `main`.
- A beta with no record goes on, and the release says nothing about the soak. A committed record of a beta's version
  must still vouch for it, or the release stops: a record of other code is worse than none.

Keep the cumulative update pin in `scripts/test/fetch-test-tools.sh` current for the base's Windows version.

### Soak a release of the default channel

Soak the release's pull request on the release Mac from a worktree of its own, as the official app with the soak's
activation file ([The official build](testing.md#the-official-build)):

```sh
git fetch origin <branch>
git worktree add <folder> <branch>
cd <folder>
git submodule update --init --checkout Packages/OSMatesEdition/Pro
OSMATES_WINDOWS_ISO=<the ISO> OSMATES_SOAK_OFFLINE_FILE=<activation file> scripts/release/release-soak.sh
```

When it passes, copy its record into the tree and push it to the pull request:

```sh
scripts/release/release-soak.sh record .build/soak/<run>
git add docs/soak/<version>
git commit -S -s -m "docs: add the <version> soak record"
git push
```

Remove the worktree with `git worktree remove --force <folder>` once the pull request merges; `--force` covers its
submodule.

## Homebrew tap

From 1.0.0, a release of the default channel goes to the Homebrew tap `osmates/homebrew-tap` as `Casks/osmates.rb`, so
that `brew install --cask osmates/tap/osmates` installs it. `scripts/release/homebrew/osmates.rb` downloads the disk
image from the release on GitHub, and its livecheck reads every build's feed and skips beta items. The release renders
it from the template, so a broken template stops the release. After the release is published, write the cask from the
published disk image, check it and commit it to the tap:

```sh
work="$(mktemp -d)"
gh release download v<version> -R osmates/osmates -p "OSMates-<version>.dmg" -D "$work"
scripts/release/cask.sh write "$work/OSMates-<version>.dmg" "$work"
scripts/release/cask.sh check --online "$work/osmates.rb"
gh repo clone osmates/homebrew-tap "$work/tap"
mkdir -p "$work/tap/Casks"
cp "$work/osmates.rb" "$work/tap/Casks/osmates.rb"
git -C "$work/tap" add Casks/osmates.rb
git -C "$work/tap" commit -S -s -m "osmates <version>"
git -C "$work/tap" push
```

Create the public tap once with `gh repo create osmates/homebrew-tap --public --add-readme`, and publish the Homebrew
install instructions with its first cask. Betas get no cask; Homebrew's convention for one would be a second cask,
`osmates@beta`, in the same tap. `make test` renders the cask with `scripts/test/test-cask.sh`, which needs no
Homebrew, and `make cask-check`, which CI runs when the cask's files change, checks the template with `brew style`,
`brew audit --cask --strict` and `brew livecheck` against `scripts/release/homebrew/appcast-fixture.xml` on 127.0.0.1,
in a throwaway tap it removes ([ADR-0127](../adr/0127-command-line-installation-and-homebrew-cask.md)).

## Test a release

[Release install tests](guest-tests.md#release-install-tests) cover Gatekeeper, first launch, updates and command-line
installation. [Update tests](guest-tests.md#update-tests) swap a build while machines run and check rollback.

See also: [Development docs](index.md), [Guest tests](guest-tests.md), [Writing docs](docs.md).
