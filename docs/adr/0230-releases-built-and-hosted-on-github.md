---
status: accepted
date: 2026-12-05
---

# ADR-0230: Releases are built on GitHub Actions from a signed tag and published on GitHub, and downloads.osmates.com redirects there

## Context

- A release is built on the release Mac: `make release`, `make publish` and `make announce` with the Developer ID
  identities, the notarytool profile and Sparkle's key in its login keychain, and the disk images, deltas, SBOMs, source
  archives and the appcast in the R2 bucket `osmates-downloads`, served at `https://downloads.osmates.com/`
  ([ADR-0083](0083-notarized-releases-and-sparkle-updates.md), [ADR-0216](0216-one-public-appcast-for-both-channels.md)).
  The tag is pushed by hand after the publish.
- The repository is public ([ADR-0229](0229-public-repository-under-mit.md)). GitHub-hosted runners cost nothing for
  it, and on the Free plan it gets environments whose secrets only chosen tags reach, tag rulesets and immutable
  releases. The private package stays in osmates/pro ([ADR-0164](0164-free-pro-and-team-editions.md)).
- The `xcode-27` image, generally available since 2026-11-23, runs macOS 27.0.1 with Xcode 27.1 at
  `/Applications/Xcode_27.1.app` and the macOS 27 SDK, which the build needs for AccessoryAccess and DiskImageKit
  ([ADR-0221](0221-current-and-previous-macos.md)); `macos-26` and `macos-latest` have no macOS 27 SDK. The standard
  runner has 3 cores, 7 GB of memory and at least 30 GB free, and a job may run 6 hours. CI's debug build of OSMatesKit
  runs about 5 times slower there than on the release Mac, so a cold release, 17 minutes on the Mac, is about 1.5 to
  2.2 hours. The image can't start a virtual machine, so the soak stays on the Mac
  ([ADR-0118](0118-windows-overnight-soak-before-release.md)).
- OSMates 0.1.0 and 0.2.0 read `https://downloads.osmates.com/appcast.xml`, 0.1.0 through osmates.com's 301, and their
  feed, notes and SBOMs name files under `https://downloads.osmates.com/` and `https://osmates.com/beta/files/`.
  Sparkle 2.10.1 follows redirects for the feed and the archives, checks the feed's EdDSA signature over its bytes and
  each archive's over the archive's bytes, and names a download from the last response's `Content-Disposition`, which
  GitHub's release downloads send. Its `generate_appcast` skips an app whose code signature doesn't verify, and makes
  the deltas of earlier releases again, byte for byte, when their disk images are in its folder.
- GitHub's latest release skips prereleases, and every release before 1.0 is a beta. A published immutable release's
  assets can't change. raw.githubusercontent.com limits anonymous clients and answers `text/plain`. GitHub Pages serves
  a project site from a branch or from a deployment, with `application/xml` and `max-age=600` for an XML file.
- `GITHUB_TOKEN` can't move a ref across a change to `.github/workflows`
  ([ADR-0092](0092-publishing-docs-with-each-release.md)). GitHub doesn't accept GitHub Actions as a bypass actor on a
  repository ruleset, so a branch ruleset that refuses updates refuses the release job's token too.
- GitHub stores artifact attestations of a public repository on every plan. `actions/attest` 4.2.2 signs an in-toto
  statement about a list of files. For a public repository, Sigstore's public-good instance issues its certificate in
  exchange for the job's OIDC token: it lasts minutes and names the repository, the file in `.github/workflows` that
  ran and its ref. Sigstore's log Rekor records the signature, and GitHub stores the attestation with the repository.
  With no predicate the statement is SLSA build provenance of the run, and with `sbom-path` it carries an SPDX or
  CycloneDX document. `gh attestation verify <file> -R <repository>` finds a file's attestations by its SHA-256 and
  checks the certificate's repository. Any step of a job with `id-token: write` can ask for that token. Since 4.0,
  `actions/attest-build-provenance` and `actions/attest-sbom` wrap `actions/attest`, and the second is deprecated.
- `Package.resolved` on `main` had lost the three packages only the private package needs, as a build without it
  rewrote the file, so an official build resolved them anew, unpinned.
- The decisions of 2026-12-05: releases run on GitHub Actions when a `v*` tag is pushed; the signing material lives in
  an environment `release` that only `v*` tags reach, with no manual approval, and only the organization's admin may
  push such a tag; the disk images, deltas, SBOMs and the source archives they need go to GitHub releases of
  osmates/osmates; R2 goes, and the feed's address and the old files' addresses keep working by redirecting to GitHub;
  the beta is public, with Discord for feedback; the soak stays on the Mac, and CI refuses a release whose committed
  soak record doesn't match its code.

## Decision

1. **A tag starts a release.** `make tag TAG=<tag>` on the release Mac runs `scripts/release/release.sh tag`: it checks
   what needs no build (the tag's form against `MARKETING_VERSION`, the notes, the soak record, a version newer than
   every item of the appcast and on no GitHub release, and for the official app the pricing and the association), then
   makes a signed, annotated tag of `main`'s commit with the message `OSMates <version>` and
   `Known issues: osmates/docs@<commit>`, and pushes it. A tag is `v<version>`, or `v<version>-beta.<n>` for the beta
   channel, and below 1.0.0 only the beta form. The tag ruleset "release tags" refuses the creation, update and
   deletion of `refs/tags/v*` to everyone but the repository's admins.
2. **The runner.** `.github/workflows/release.yml` runs on that push on GitHub's `xcode-27` runner with
   `DEVELOPER_DIR=/Applications/Xcode_27.1.app/Contents/Developer`, so a new default Xcode on the image never changes a
   release's toolchain, and fails when the image no longer has it. The job checks out the tag with its whole history,
   builds libtpms and the GPU renderer from source with no cache, so a release takes no binary another run wrote, and
   deletes the renderer's checkout before the archive. Only then does it check out the private package or install
   any credential, so no third-party build runs beside them. Every action is pinned to a commit.
3. **Credentials.** They are secrets of the environment `release`, whose deployment policy admits the tag pattern `v*`
   alone and which has no reviewer: `PRO_DEPLOY_KEY`, a read-only deploy key of osmates/pro; `DEVELOPER_ID_P12` and
   `DEVELOPER_ID_P12_PASSWORD`, the Developer ID Application and Installer identities; `NOTARY_API_KEY_P8`,
   `NOTARY_API_KEY_ID` and `NOTARY_API_ISSUER_ID`, a team API key for `notarytool`; `APP_PROVISIONING_PROFILE` and
   `WORKER_PROVISIONING_PROFILE`; `SPARKLE_PRIVATE_KEY`; `DISCORD_RELEASES_WEBHOOK`. A job maps a secret into the one
   step that uses it. The identities go into a keychain file of the job's own with a random password, never a login
   keychain, after every third-party build outside Xcode; the keychain, the notary key file and the profiles are
   removed at the job's end whatever happened. The repository holds no secret.
4. **The jobs.** `build`, in `release`: checks the tag, checks out the private package at the commit the tag records,
   builds, signs and notarizes (`release.sh build`), writes the appcast (`release.sh feed`, the only step with Sparkle's
   key), encrypts the dSYMs (`release.sh dsyms`), and keeps what follows in an artifact for a day. `attest`, with
   `id-token: write`, `attestations: write` and no secret: attests that artifact's files (point 15). `publish`, after
   `attest`, with `contents: write` and no secret: the GitHub release (point 6), then the appcast (point 7). `site`:
   fast-forwards `site` to the tag's commit with `GITHUB_TOKEN` (ADR-0092 point 6); the branch's ruleset "site" refuses
   its deletion and any move that is not a fast-forward to everyone but the repository's admins. `announce`, in
   `release`: posts to Discord ([ADR-0154](0154-beta-updates-and-release-announcements.md) point 13). One release runs
   at a time, and no feed names a file before its release is public.
5. **Checks.** `release.sh build` runs every check `release.sh` made on the Mac, among them the soak's gate of ADR-0118
   point 17, whose record's macOS major is the SDK's. Before that, `release.sh check-tag` stops unless the tag is
   annotated, verified by GitHub, of the right form for `MARKETING_VERSION`, on `main`, and names a commit on `main` of
   osmates/docs, and unless no published release has it. `Package.resolved` holds the official app's pins, the private
   package's dependencies among them. The archive, and every other scripted xcodebuild, passes
   `-onlyUsePackageVersionsFromResolvedFile`, and the tree must be unchanged after the archive, so a release never
   resolves a package anew.
6. **Assets.** Each release is a GitHub release of its tag, titled `OSMates <version>`, a prerelease for a beta and the
   latest release for the newest of the default channel, whose text is the release's notes, with these assets:
   `OSMates-<version>.dmg`, its deltas `OSMates<version>-<earlier>.delta`, `OSMates-<version>.spdx.json`, a copy of
   each `<component>-source.tar.gz` its SBOM names, and `OSMates-<version>-dSYMs.zip.age`, the dSYMs encrypted with age
   to a key whose private half stays on the release Mac, since `osmatesd`'s carries the private package's debug
   information. Releases are immutable: `publish` uploads to a draft, checks every asset's digest against the build's
   SHA-256, publishes, and checks that each download address answers with the file's size. GitHub attests each
   published release with its assets' digests, which `gh release verify-asset <tag> <file> -R osmates/osmates` checks,
   and each asset has the attestations of point 15 before the release is public.
7. **The appcast.** `appcast.xml` is the file of the orphan branch `appcast`, which GitHub Pages serves at
   `https://osmates.github.io/osmates/appcast.xml`. `release.sh build` reads it with git and records its blob;
   `publish` writes the new feed with one commit through the contents API, refused when the branch no longer has that
   blob, asks Pages to build, and waits until both feed addresses serve it. Every item names its files in its own
   release, `https://github.com/osmates/osmates/releases/download/<that item's tag>/<file>`: `generate_appcast` gives
   its one prefix to every item whose disk image is in its folder, so `appcast.sh` points each item at the release that
   holds its files, checks that each keeps the published feed's lengths and signatures, and signs the feed again
   ([ADR-0083](0083-notarized-releases-and-sparkle-updates.md) point 6). The first release this way moves 0.1.0's and
   0.2.0's items to their releases too. No organization Pages site or custom domain is set, which would move the
   project's address.
8. **downloads.osmates.com.** It stays every build's `SUFeedURL` and has no server: a proxied placeholder record and
   Cloudflare Single Redirect rules of the zone `osmates.com`, in order: 0.1.0's disk image and SBOM 301 to the same
   names in `v0.1.0-beta.1`; 0.2.0's disk image, SBOM, delta and the two source archives 301 to the same names in
   `v0.2.0-beta.1`; `/appcast.xml` 302 to the Pages address; anything else 302 to `https://osmates.com/download`. The
   feed's 302 lets its host move with one rule and no app release. No release names a new file under
   downloads.osmates.com. osmates.com keeps 0.1.0's own addresses, `/beta/appcast.xml` and `/beta/files/*`, answering
   301 to downloads.osmates.com.
9. **The public log.** The archive's output goes to a file on the runner, and the log shows its error lines alone, a
   file of the private package by its path and line, so the private package's source stays out of the public log. The
   artifact holds the encrypted dSYMs, never plain ones.
10. **Dry run.** Release run by hand on `main` with a tag builds as that tag would, in no environment and so with no
    secret: without the private package, signed ad hoc rather than with the Developer ID and not notarized, with the
    SBOM, the notes and an appcast signed by a throwaway key. It attests and uploads nothing, reports each check that
    would refuse the release, and fails at its end if one did.
11. **Failures.** A run that fails before `publish` leaves no file public, at most a draft the next run of the tag
    deletes, and after `attest` the attestations of files no release has; the tag is deleted and pushed again.
    `publish`, `site` and `announce` pass when their part is done already, and `attest` only adds attestations, so
    Re-run failed jobs finishes a release. A published release whose bytes differ from a build's stops for good, and
    the next release needs a new version.
12. **On a Mac.** `make release TAG=<tag>` runs the same two steps with the identities, the notarytool profile and
    Sparkle's key of the Mac's login keychain, and publishes nothing. If GitHub Actions can't run a release,
    `publish.sh` publishes that build with the person's own `gh`, and that release has GitHub's attestation alone.
13. **The beta is public.** osmates.com's download page offers the newest release, or the newest beta while there is
    none, to anyone, and the official build runs Free until its person signs in. The gated page, the email waitlist,
    the invites and the site's Discord sign-in go; Discord stays where releases are announced and testers report
    problems ([ADR-0216](0216-one-public-appcast-for-both-channels.md) point 7).
14. **No R2.** `scripts/release/r2.sh`, the AWS CLI, the R2 values, `FIRST_RELEASE`, `make publish` and `make announce`
    are gone, and so is the bucket once the redirects answer every old address.
15. **Attestations.** `attest` runs on `ubuntu-latest` after `build`, with the artifact and nothing else: no checkout,
    no secret, and only `id-token: write` and `attestations: write`, which `build` never gets, since its third-party
    build scripts could ask for the token that signs. With `actions/attest` 4.2.2, pinned to its commit, it attests
    the build's provenance of every asset of point 6 and of `appcast.xml`, as one statement, then the SBOM for the disk
    image and its deltas, which install the app the SBOM describes. Both carry a certificate from Sigstore's
    public-good instance, Rekor logs them, and GitHub stores them with osmates/osmates.
    `gh attestation verify <file> -R osmates/osmates` checks a download's provenance,
    `--signer-workflow osmates/osmates/.github/workflows/release.yml` limits it to `release.yml`, and
    `--predicate-type https://spdx.dev/Document/v2.3` checks the SBOM's attestation instead.

## Consequences

- A release takes about 2 hours on the runner after the release pull request merges. A release of the default
  channel also takes the soak's 4 to 6 hours on the Mac before it; a beta has no soak
  ([ADR-0118](0118-windows-overnight-soak-before-release.md) point 17).
- The release no longer needs the release Mac or its login keychain. The Mac keeps the soak and `make tag`.
- Anyone can read a release's log and how it was built. GitHub's release attestation ties each asset to its release,
  and the build's provenance ties each asset and the appcast to the run of `release.yml` and the tag's commit that
  made them. Releases up to 0.3.1 have neither the provenance nor the SBOM's attestation.
- `gh attestation verify` needs a signed-in `gh`. The appcast's attestation holds for the feed until the next release
  writes another.
- Each release carries its own copy of the source archives its SBOM names.
- Updates depend on Cloudflare's rules for one 302 and on GitHub Pages and GitHub's release downloads. A move to another
  host is a rule's target and a branch to publish from, with no app release.
- The first release from a tag signs the feed again with 0.1.0's and 0.2.0's items moved to GitHub, after which the
  site and the account service need only GitHub's prefix.
- A release whose range changes `.github/workflows`, or that follows a docs fix cherry-picked onto `site`, moves `site`
  by hand: an admin runs the push its `site` job prints. The first release from a tag does.
- A fix to the release scripts after a soak needs no new soak; a change to the app's code does.
- The image updates weekly. When it drops Xcode 27.1, releases fail until `release.yml` names the Xcode to use.
- Losing the age key loses every release's dSYMs; it is kept with the other recovery material.

## Alternatives

- A self-hosted runner on the release Mac: GitHub advises against them on public repositories, the Free plan can't
  limit a runner to the release, and a job would run under the account that holds the login keychain and every running
  machine.
- `xcode-27-xlarge`: billed, and the standard runner fits the 6 hours.
- Required reviewers on the environment: the tag ruleset already decides who starts a release.
- The feed as an asset of a release, or at `releases/latest/download/appcast.xml`: immutable releases freeze assets,
  and the latest release skips prereleases, which every release before 1.0 is.
- The feed on raw.githubusercontent.com: rate-limited for anonymous clients and served as `text/plain`.
- Pages deployed from the release job: it still needs a store of the current feed to read and compare against; the
  branch is that store, and Pages serving it is one deployment less.
- The feed through osmates.com's Worker: a Worker run per check, which ADR-0216 chose against.
- Keeping R2 for the files: two hosts, and a credential in every release.
- Putting back each earlier item's URLs from the fetched feed: 0.1.0's and 0.2.0's items would name downloads.osmates.com
  for good, and the site and the account service would accept two hosts for good.
- Plain dSYMs as an artifact: anyone signed in can download a public repository's artifacts, and an artifact expires.
- The release attestation alone: it says which release holds a file, not what built it, and leaves out the appcast.
- Attesting in `build`, which has the files first: its third-party build scripts could ask for the token that signs.
- `actions/attest-build-provenance` and `actions/attest-sbom`: wrappers of `actions/attest` since 4.0, and the second
  is deprecated.
- Caching libtpms and the renderer: about 15 minutes saved against a binary another run wrote.

## Amendments

- Point 15 and a bullet of the context are added, and points 4, 6, 10, 11 and 12, the consequences and the
  alternatives on attestation are rewritten in place, on 2026-12-07: `attest` attests the build's provenance of every
  file a release publishes, and the SBOM for the disk image and its deltas, before `publish`.
