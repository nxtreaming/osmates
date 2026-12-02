---
status: accepted
date: 2026-12-03
---

# ADR-0216: Releases of both channels come from one public appcast at downloads.osmates.com, and the private beta is gated on the website alone

## Context

- [ADR-0154](0154-beta-updates-and-release-announcements.md) gates the beta's feed and files behind osmates.com's
  Worker. `SUFeedURL` is the build setting `OSMATES_FEED_URL`, which only `make release` sets, to
  `https://osmates.com/beta/appcast.xml`. A beta build links the Mac to Discord through `ASWebAuthenticationSession`,
  PKCE and `osmates://beta/linked`, keeps a token in the login keychain (`com.osmates.OSMates.beta`), and Sparkle sends
  it as `OSMates-Beta-Token`. The files sit in the folder `beta/` of the R2 bucket `osmates-downloads` (`R2_FOLDER`),
  named under `https://osmates.com/beta/files/`. A beta build always allows `beta`, and its switch shows on and
  disabled. `release.sh` refuses a release of the default channel while the addresses are the gated ones.
- The decisions of 2026-12-03: one permanent appcast at `https://downloads.osmates.com/appcast.xml`, a static object on
  the bucket beside the disk images, served by the bucket's custom domain, with both channels in it; Sparkle 2's
  channels, with a switch in Settings > Updates that is always shown; the 0.1.0 feed and file addresses answer a
  permanent 301; the app has nothing to do with Discord; Discord is a layer of the website for the beta period only,
  removable without an app or appcast change; the disk images are public, and links can be shared; no Homebrew cask
  for beta builds.
- 0.1.0 as shipped: `SUFeedURL` `https://osmates.com/beta/appcast.xml`, Sparkle 2.10.1, `SURequireSignedFeed` and
  `SUVerifyUpdateBeforeExtraction` on, `OSMatesReleaseChannel` `beta`, no App Transport Security exceptions. Its
  delegate allows `beta` by its running channel, so it takes betas with or without a token.
- Sparkle 2.10.1:
  - an item without `<sparkle:channel>` is on the default channel. An updater sees the default channel plus what
    `allowedChannels(for:)` returns, and can't leave the default channel. Sparkle's documentation steers betas from a
    feed set in code to channels;
  - `generate_appcast` keeps 3 versions per branch, and once the default channel's newest passes a channel's newest,
    keeps only that channel's newest. An existing item whose archive is in its folder gets the new
    `--download-url-prefix` and its notes from the archive's `.md`; its date, channel and minimum system version stay;
  - the feed's request ignores the local cache and carries each `httpHeaders` entry. The downloader's `URLSession`
    delegate has no redirect method, so redirects are followed and only the final status counts;
  - with `SURequireSignedFeed`, the trailing signature comment is checked with EdDSA over the bytes. No URL takes part.
    The feed is parsed relative to the final URL, which only matters for relative links; ours are absolute;
  - the documentation asks for HTTPS that meets App Transport Security and a static `SUFeedURL` in Info.plist.
- A host loading the `Sparkle.framework` of `OSMates-0.1.0.dmg`, with 0.1.0's `SUPublicEDKey`, `SURequireSignedFeed`,
  `allowedChannels` `["beta"]` and an `OSMates-Beta-Token` header, followed a chain of two cross-origin 301s to the
  signed feed, sent the header to every hop, verified the feed and found the beta item. One byte changed in the feed's
  `<title>` failed with "The update feed is improperly signed". Nothing in 0.1.0 checks the feed's host:
  `URLSessionBetaService` refuses redirects, but it calls only `/beta/api/*`.
- Other Sparkle apps outside the App Store ship one feed with a beta channel that a build allows when it is a
  prerelease or when a "beta updates" switch is on, and the switch resets Sparkle's cycle. Separate feeds through
  `feedURLStringForUpdater:` are the older way.
- Cloudflare R2: r2.dev is rate-limited and for development; production goes through a custom domain, with
  Cloudflare's cache, WAF and access rules. A public bucket doesn't list its contents. Cloudflare caches `.dmg` by
  extension and not `.xml`, and respects the origin's `Cache-Control`. On downloads.osmates.com a disk image answers
  `public, max-age=31536000, immutable` from the edge cache, the feed `public, max-age=300` from R2 on every request,
  `http://` answers 301 to `https://`, and `/` answers 404.
- Homebrew: `homebrew/cask-versions` is archived and its casks moved into `homebrew/cask`. The Cask Cookbook gives
  another release channel the standard cask's token with an `@<channel>` suffix, such as `@beta`, and the unversioned
  cask follows the channel most people should use.

## Decision

1. **One feed.** `https://downloads.osmates.com/appcast.xml`, the object `appcast.xml` at the root of
   `osmates-downloads`, served by the bucket's custom domain. `OSMates/Info.plist` has it as a literal `SUFeedURL`:
   every build carries the same feed, and no build setting sets it. The updater starts only with `SUPublicEDKey`,
   which only `make release` sets, so Debug builds and builds from source never check. Moving the hosting later
   repoints the `downloads` name; nothing in the app or the feed changes.
2. **Files at the bucket's root.** One prefix serves Sparkle, the cask, the notes and the SBOM; channels live in the
   feed, not in paths:

   | Key | Content type | Cache-Control |
   | --- | --- | --- |
   | `appcast.xml` | `application/xml` | `public, max-age=300` |
   | `OSMates-<version>.dmg` | `application/x-apple-diskimage` | `public, max-age=31536000, immutable` |
   | `OSMates<version>-<earlier>.delta` | `application/octet-stream` | the same |
   | `OSMates-<version>.spdx.json` | `application/spdx+json` | the same |
   | `<component>-source.tar.gz` | `application/gzip` | the same |

   `R2_FOLDER` is gone. The Makefile sets `OSMATES_DOWNLOADS ?= https://downloads.osmates.com/` once, and
   `OSMATES_FEED_URL` is gone. `release.sh` checks that `OSMATES_DOWNLOADS` is https, has no query and ends in `/`,
   and that `SUFeedURL` is `${OSMATES_DOWNLOADS}appcast.xml` on either channel, in `OSMates/Info.plist` before the
   build and in the built app after it, so the literal and the Makefile can't drift. A published file is never
   written again; only `appcast.xml` is ([ADR-0094](0094-snapshots-before-machine-version-changes.md)). The bucket's
   r2.dev access is off, Always Use HTTPS stays on, and the feed has no cache rule: R2 answers every check.
3. **Channels.** A beta's item carries `<sparkle:channel>beta</sparkle:channel>` (`make release CHANNEL=beta`); a
   release of the default channel carries none, and there is none until 1.0.
   - `SoftwareUpdater.includesBetaVersions` is the app's default `includesBetaVersions`, and without one `isBeta`, the
     build's `OSMatesReleaseChannel` being `beta`. `UpdateChannels.allowed(includesBetaVersions:)` is `["beta"]` while
     it is on and `[]` otherwise; the running channel no longer forces betas.
   - Settings > Updates always shows Include beta versions, "Betas come before a release, to try what it changes.",
     enabled whenever Sparkle runs. A change writes the default and calls `resetUpdateCycleAfterShortDelay()`.
   - The default is read, never written: a tester who never touched the switch reads off once a stable build is
     installed.
   - A 0.1.0 Mac stays on betas: its own delegate allows `beta` by its running channel.
4. **Release tooling.** `make release VERSION=<version> [CHANNEL=beta]`, `make publish` and `make announce` take both
   kinds: no channel is refused, since both have public addresses. `scripts/release/{r2,publish,appcast}.sh` read and
   write keys at the bucket's root. `appcast.sh` still refuses an enclosure outside `OSMATES_DOWNLOADS` and checks
   that the other channel's newest item stays. `cask.sh` writes `osmates.rb` for a release of the default channel
   only.
5. **0.1.0's addresses answer 301, for good.**

   | Request | Answer |
   | --- | --- |
   | `GET` or `HEAD https://osmates.com/beta/appcast.xml` | `301 Location: https://downloads.osmates.com/appcast.xml` |
   | `GET` or `HEAD https://osmates.com/beta/files/<name>` | `301 Location: https://downloads.osmates.com/<name>` |

   osmates.com's static assets answer them from `public/_redirects`, before the Worker, with no token check. They stay
   after the beta: a 0.1.0 Mac with automatic checks off may come back any time, and 0.1.0's notes link `/beta/files/`
   for its SBOM and sources. The root feed and the root copies of 0.1.0's files exist before the site answers the
   301s.
6. **No beta link in the app.** The token, `osmates://beta/linked`, the `OSMates-Beta-Token` header,
   `SparkleUpdater.httpHeaders`, `BetaService`, `BetaAccount`, the domain's beta types, `BetaModel`,
   `BetaConnectionView`, `URLSessionBetaService`, `TestBeta`, `FakeBetaService`, `FakeBetaSite`, the Beta Updates
   section of Settings and of the welcome, their words and their tests are gone. `WebAuthentication`,
   `SystemWebAuthentication`, `FakeWebAuthentication`, `BrowserCallback.customScheme`
   ([ADR-0212](0212-account-sign-in-and-entitlements.md)'s private-use fallback), `KeychainSecretStore`'s delete by
   reference and the `osmates://` scheme stay. The welcome asks testers to turn on Send crash reports when
   `updater.isBeta` and reports can be sent. Help has Report a Problem… after Known Issues and before Collect
   Diagnostics…, which opens `HelpLinks.reportProblem`, `https://osmates.com/docs/report-a-problem`. That page names
   where to report today, so moving that place after the beta is a guide edit.
7. **The private beta is the website's.** osmates.com keeps the gated beta page (sign in with Discord, the Beta role,
   the rules), the email waitlist, the batched invites and the Discord join, as a layer it can remove after the beta:
   the download page then turns public and the Discord data goes, with no change to the app or the appcast. The page
   links the public disk image.
8. **Announcements.** [ADR-0154](0154-beta-updates-and-release-announcements.md) point 13, as amended on 2026-12-01,
   carries over: `make announce` posts to `#osmates-releases`, linking `https://osmates.com/beta`, the beta layer's
   page. It changes when the layer goes.
9. **Homebrew.** No `osmates@beta`: it would hand the disk image out past the gated page. The stable cask `osmates` in
   `osmates/homebrew-tap` comes with 1.0 ([ADR-0127](0127-command-line-installation-and-homebrew-cask.md)); its
   livecheck reads this feed and skips channel items. If betas go public later, Homebrew's convention is
   `osmates@beta` in the tap, with a livecheck for the `beta` channel.
10. **The release suite from 0.1.0.** `IntegrationTests.ReleaseInstall` has no `connectsABeta()` and no
    `OSMATES_RELEASE_BETA_SIGN_IN`. With `OSMATES_RELEASE_PREVIOUS_DMG=OSMates-0.1.0.dmg`, `updatesThroughSparkle` is
    the end-to-end check that 0.1.0 updates through the 301.
11. **Not used now.** Phased rollout (betas want every tester at once, and a check the person asks for skips it),
    critical and informational updates and `minimumAutoupdateVersion` are each a `generate_appcast` flag when wanted;
    phased rollout is looked at again for 1.0. `SURequireFeedBundleIdentifier` waits for a stable Sparkle 2.11.

## Consequences

- A disk image can be downloaded by anyone who has its URL; the gate covers the beta page, not the bytes.
- Every build carries the feed, and only a release's build checks it.
- Updates need no Worker run: the bucket's domain serves ranges, conditional requests and the edge cache itself, and
  keeps serving whatever the site does.
- The release reads the bucket through R2's S3 API as before, so `make release` and `make publish` still need the R2
  values.
- A 0.1.0 Mac that was linked says "Can't check your beta access right now." in Settings once the site drops the link's
  routes, and Connect… leads to a page that isn't there. Its updates keep coming through the 301. The guide's beta
  page says so, and the next release removes the section.
- 0.1.0 Macs keep the keychain item `com.osmates.OSMates.beta`, worthless once the site's tokens are gone. No code
  removes it.
- Testers who never touched Include beta versions read off once they install a stable build.
- The five objects under `beta/` stay until the first release after 0.1.0 has passed its release suite from 0.1.0, then
  go.

## Alternatives

- The feed through osmates.com's Worker: a Worker run per check, ranges and conditional requests by hand, and updates
  tied to the site.
- A folder per channel: channels live in the feed, and a folder would split what Sparkle, the cask, the notes and the
  SBOM share.
- Separate feeds chosen with `feedURLStringForUpdater:`: the older way, which Sparkle's documentation steers away from.
- Keeping the token on a public feed: app code, a keychain item and site tables that gate nothing.
- Writing the switch's default at a beta's first launch, so testers stay on betas after 1.0: it decides for them at a
  launch they don't see; the switch is always there instead.
- Removing 0.1.0's keychain item at launch: it would touch the login keychain in every Debug run and stay forever as a
  migration.
- A cask for betas, or `osmates@beta` now: it hands the disk image out past the gated page.
