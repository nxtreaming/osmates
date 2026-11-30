# Release OSMates

Prepare release notes, signing credentials, a notarized disk image and its published update feed.

## Version and notes

A release's version is `MARKETING_VERSION` in `Configs/Shared.xcconfig`: each beta is `0.N.0`, counting up from 0.1.0,
a fix `0.N.P`, and 1.0.0 is the first stable release. `CFBundleVersion` is the same number, which Sparkle compares, and a version is
published once ([ADR-0083](../adr/0083-notarized-releases-and-sparkle-updates.md)). Set it in the release's pull
request, with the update's notes in `docs/releases/<version>.md`: no title, and only the Keep a Changelog headings that
apply, as `## Added`, `## Changed`, `## Deprecated`, `## Removed`, `## Fixed` and `## Security`, and links that are
absolute URLs. `make release` refuses a version without its notes. Sparkle shows them, then Known issues, the sections
of [`docs/guide/known-issues.md`](../guide/known-issues.md) with their links made absolute, among them the unsigned
Windows agent's, which links `https://osmates.com/docs/windows-guest-agent`
([ADR-0089](../adr/0089-windows-agent-versioning-and-signing.md) point 4), then links to
its SBOM and to WinFsp's source, which it puts beside the DMG
([ADR-0087](../adr/0087-open-source-notices-and-sbom.md)), then the release before it on its channel, from the
appcast, and the guide's way back to it
([ADR-0094](../adr/0094-snapshots-before-machine-version-changes.md)).
## Build and publish

After the merge, tag the merge commit `v<version>`, or `v<version>-beta.<n>` for Sparkle's beta channel, and push the
tag: `.github/workflows/release.yml` checks that the commit is on `main` and has that `MARKETING_VERSION`, runs the
targets below on it, `make release`, `make publish` and `make announce`, then moves the branch `site` to the tag through
GitHub's refs API, which osmates.com publishes the docs from. GitHub refuses that move with the job's token when it crosses a change to `.github/workflows`: then the job
fails and prints the `git push --force origin <tag>^{commit}:refs/heads/site` to run by hand. If a release stops
before it publishes, delete its tag before you tag that version again. The same targets make a release on a Mac:

```sh
make release VERSION=0.2.0 CHANNEL=beta      # .build/release/0.2.0: the notarized DMG, its checks, dSYMs, appcast
make publish VERSION=0.2.0                  # uploads feed/ to the bucket behind OSMATES_DOWNLOADS
make announce VERSION=0.2.0                 # posts docs/releases/0.2.0.md to #osmates-releases, or skips without the webhook
make sbom DMG=<image>                       # a disk image's SPDX document and WinFsp's source beside it, by hand
```

## Channels and downloads

While the beta is private, the Makefile sets `OSMATES_FEED_URL` to `https://osmates.com/beta/appcast.xml`, the app's
`SUFeedURL`, and `OSMATES_DOWNLOADS` to `https://osmates.com/beta/files/`, the URL the appcast, the notes and the SBOM
name the files under. osmates.com's Worker serves both from the folder `beta/` of the R2 bucket `osmates-downloads` to a tester's Mac or
browser alone, so `make release` without `CHANNEL=beta` stops: a build of the default channel can't connect to them.
A release of the default channel needs both set to public addresses, with the feed at `<downloads>appcast.xml`, where
its Homebrew cask's livecheck reads it. No other build has a feed: `Configs/Shared.xcconfig` leaves
`OSMATES_FEED_URL` empty, and the updater starts only with a feed and a key
([ADR-0154](../adr/0154-beta-updates-and-release-announcements.md)).

A release on the default channel also gets its Homebrew cask, `.build/release/<version>/osmates.rb`, beside `feed/` and
not in it, so `make publish` never uploads it: `scripts/release/cask.sh write` fills `scripts/release/homebrew/osmates.rb` with the
version, the disk image's SHA-256 and the downloads URL. A beta gets none. `make test` renders it with
`scripts/test/test-cask.sh`, which needs no Homebrew, and `make cask-check`, which `.github/workflows/cask.yml` runs when the
cask's files change, checks the template with `brew style`, `brew audit --cask --strict` and `brew livecheck` against
`scripts/release/homebrew/appcast-fixture.xml` on 127.0.0.1, in a throwaway tap it removes
([ADR-0127](../adr/0127-command-line-installation-and-homebrew-cask.md)).

A build before 1.0.0, or one released with `CHANNEL=beta`, is a beta: About says so beside its version, and Help > Known
Issues links what it lacks
([ADR-0155](../adr/0155-library-window-and-shared-engine.md)).
`CHANNEL` sets the build setting `OSMATES_RELEASE_CHANNEL`, which the app's and the worker's Info.plist carry as
`OSMatesReleaseChannel` and the release checks
([ADR-0092](../adr/0092-publishing-docs-with-each-release.md)).
A release also sets `OSMATES_REPORTS_URL`, which the app's Info.plist carries as `OSMatesReportsURL`, and checks that
only the app's binary carries `OSMatesReports`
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
account: it stops before building unless `Packages/OSMatesEdition/Pro` is a submodule the commit records, checked out at
that commit with no changes, and after building unless `osmatesd` alone carries `OSMatesPro` and reads neither of the
Debug defaults `TestEdition` and `TestAccount`. Only a beta before 1.0.0 may leave the private package out, and then
gives everyone everything. Every release writes the release commit's date in UTC to the app's `OSMatesReleaseDate`,
which Pro's year of updates covers releases by, and checks it. `appcast.sh write` dates the release's appcast item with
the same date, which the app's Sparkle delegate compares with the year of updates, and checks it. The official app also
stops until `ThirdParty/virtio-win/component.json` names viofs' source commit, which goes beside the DMG with WinFsp's,
as it hands WinFsp on under plain GPLv3. See [Editions](building.md#editions).

After building, it checks that each slice of the app, `osmatesd`, the worker, `osmates` and `osmates-remoted` carries
Enhanced Security's entitlements exactly as `ENHANCED_SECURITY` in `scripts/release/release.sh` lists them
([ADR-0181](../adr/0181-enhanced-security-for-mac-programs.md)). Change that list and the targets' entitlements files
together; `scripts/test/test-release.sh` compares them. It also stops unless `osmatesd`, `osmates` and
`osmates-remoted` have an arm64e slice, and unless the app's App Intents metadata names the five intents and
`MachineEntity` with four App Shortcuts on four intent types
([ADR-0180](../adr/0180-app-intents-for-library-machines.md)). The worker must embed the installed
`OSMates Worker Developer ID` profile and claim `com.apple.developer.accessory-access.usb` in each slice. The archive
names the profile through the worker's `OSMATES_WORKER_PROFILE`, which other builds leave empty to sign automatically,
and `Configs/ExportOptions.plist` maps the worker to it.

The official app must embed the installed `OSMates Developer ID` profile and claim exactly
`webcredentials:account.tablepro.app` and `applinks:account.tablepro.app` in `com.apple.developer.associated-domains`
in each slice, so its sign-in in the browser comes back at
`https://account.tablepro.app/oauth/callback/osmates-macos`
([ADR-0212](../adr/0212-account-sign-in-and-entitlements.md)). Its archive alone sets `OSMATES_APP_PROFILE` to the
profile and `OSMATES_APP_ENTITLEMENTS` to `OSMates/OSMatesOfficial.entitlements`, and its export maps
`com.osmates.OSMates` to the profile. A beta built without the private package must carry neither. No other bundle
may carry a profile.

### First release

A missing appcast can mean an unconfigured bucket, so the command stops without one. For the first release, use
`make release VERSION=0.1.0 CHANNEL=beta FIRST_RELEASE=1`, made on a Mac: `release.yml` never sets `FIRST_RELEASE`, so
the first release cannot come from a tag. After its `make publish`, run `make announce VERSION=0.1.0` with
`DISCORD_RELEASES_WEBHOOK` set to the webhook URL, then tag it `v0.1.0-beta.1` and push the tag: the release job sees the
disk image in the bucket, skips the build and the announcement, and only moves `site`. It skips only the newest version
of the published appcast, on the tag's channel, with no tag of that version on another commit. It stops at
a disk image the appcast doesn't list, which a publish cut off before its appcast leaves.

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
`R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY` and `R2_BUCKET` (`osmates-downloads`; the Makefile's `R2_FOLDER` is `beta/` while the beta is private)
in the environment, from an R2 API token with Object Read & Write on that bucket. The gated URLs answer 401 to anyone
without a tester's token, so `scripts/release/appcast.sh` reads the published appcast with `get-object` and looks for a
published disk image with `head-object`, through `scripts/release/r2.sh`, and `release.sh` hands the four values to it alone,
never to the build. `make publish` uploads what the bucket does not have, and stops at a file the bucket
has with other bytes, since the appcast describes the local one: once a disk image is up, its version is spent, and a
release made again needs a new `MARKETING_VERSION`. The release job takes the same credentials from repository secrets:
`DEVELOPER_ID_P12` (one `.p12` with both identities, base64) and `DEVELOPER_ID_P12_PASSWORD`,
`WORKER_PROVISIONING_PROFILE` (the worker's `.provisionprofile`, base64), `APP_PROVISIONING_PROFILE` (the official
app's `.provisionprofile`, base64, which a beta without the private package doesn't need), `NOTARY_API_KEY_P8` (the
`.p8`, base64), `NOTARY_API_KEY_ID` and `NOTARY_API_ISSUER_ID`, `SPARKLE_PRIVATE_KEY` (what
`generate_keys --account osmates -x <file>` writes), and the four `R2_` values, which the job that reads the tag gets
too. `make announce` posts to `#osmates-releases` on Discord through the secret `DISCORD_RELEASES_WEBHOOK`, the
channel's webhook URL, as OSMates: a line naming the version, then one embed with `docs/releases/<version>.md`, cut before a
heading to fit Discord's 4,096 characters, "Full notes in the update window." and a link to `https://osmates.com/beta`,
with no mentions. Without the secret it says it skips. The URL reaches `curl` only through a config on a pipe, and a
post Discord refuses fails the step without failing the release; run `make announce` again. `scripts/test/test-announce.sh`
checks the message and the post against `scripts/test/fakes/curl`, and `scripts/test/test-release.sh` and
`scripts/test/test-appcast.sh` check the addresses and the bucket's reads against `scripts/test/fakes/aws`, all in `make test`.

A release needs the network for timestamps and notarization. It downloads the appcast's disk images so Sparkle
can build delta updates.

## Release soak and publication

Follow [Release soak](guest-tests.md#release-soak) to run the checks and commit the required record.
Keep the cumulative update pin in `scripts/test/fetch-test-tools.sh` current for the base's Windows version.

The release job moves `site` to the tag. Update osmates.com's docs pin and deploy it the same day.
Until that deploy, a page new in the release returns 404; the release notes include known issues in full.

## Homebrew tap

The `tap` job in `release.yml` commits a default-channel release's `osmates.rb` to the Homebrew tap `osmates/homebrew-tap`
as `Casks/osmates.rb`, after `scripts/release/cask.sh check --online` passes on it, so that `brew install --cask
osmates/tap/osmates` installs it. It runs only once the repository variable `HOMEBREW_TAP` names the tap, and pushes
with `TAP_DEPLOY_KEY`, a deploy key with write access to the tap alone; `GITHUB_TOKEN` reaches only this repository.
To set up the public tap, run these commands once from a temporary folder:

```sh
gh repo create osmates/homebrew-tap --public --add-readme
ssh-keygen -t ed25519 -N '' -C homebrew-tap -f tap-key
gh repo deploy-key add tap-key.pub -R osmates/homebrew-tap --allow-write -t release
gh secret set TAP_DEPLOY_KEY -R osmates/osmates < tap-key
gh variable set HOMEBREW_TAP -R osmates/osmates -b osmates/homebrew-tap
```

Then delete the folder with the key. Until then the job is skipped, and a beta never runs it. Publish the Homebrew install instructions when the first cask is available.

## Test a release

[Release install tests](guest-tests.md#release-install-tests) cover Gatekeeper, first launch, updates and command-line
installation. [Update tests](guest-tests.md#update-tests) swap a build while machines run and check rollback.

See also: [Development docs](index.md), [Guest tests](guest-tests.md), [Writing docs](docs.md).
