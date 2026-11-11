---
status: proposed
date: 2026-11-05
---

# ADR-0154: A beta's Mac links to osmates.com for its gated updates, and each release is announced in Discord

## Context

The decision of 2026-11-05 is that the private beta is free for every tester, with no license or plan code. Testers
are members of the OSMates Discord server with the `Beta` role who accepted its rules, and report in its
`#beta-feedback` forum. Testers download the disk image through the gate, Sparkle updates keep working for testers, and the source
repository stays private through the beta. The app has no Report a Problem item and uploads no diagnostics: Help >
Collect Diagnostics… stays as it is.

osmates.com's Worker is the gate. The DMGs, deltas, SBOMs, source archives and the appcast sit in the folder `beta/` of the R2
bucket `osmates-downloads` (`R2_FOLDER`). That bucket is public at downloads.osmates.com, so a beta file is reachable
there by its exact name: the gate guards the page, the feed and the notes, not the bytes (2026-11-05). The Worker serves `/beta/appcast.xml` byte for byte and `/beta/files/<name>` to a browser's session
cookie or to a Mac's token in the header `OSMates-Beta-Token`. A token request answers 401 for no or an unknown token,
403 for someone who isn't a tester now, and 503 with `Retry-After: 600` while Discord can't answer past its 72 hours of
grace. A Mac gets its token once: `GET /beta/app/authorize` with `state` (16 to 128 of `A-Z a-z 0-9 . _ ~ -`), an S256
`code_challenge` of 43 characters and `code_challenge_method=S256` signs the tester in with Discord when the browser
has no session, then redirects to `osmates://beta/linked?code=<code>&state=<state>`, or `?error=access_denied` or
`?error=temporarily_unavailable` with the app's state. `POST /beta/api/token` takes the form fields `code` and
`code_verifier` and answers `{"token", "name"}`, or 400 `invalid_request` or `invalid_grant`, or 429 `slow_down`. A
code works once, for 5 minutes. `DELETE /beta/api/token` forgets the Mac with 204. `GET /beta/api/me` answers
`{"name", "access"}`, `access` one of `active`, `rules`, `ended`, `unavailable`, and 401 when the Mac isn't connected.

Sparkle's `SPUUpdater.httpHeaders` covers checking for updates, downloading release notes and downloading updates, and
`resetUpdateCycleAfterShortDelay()` reads the feed again soon. URLSession reserves `Authorization`, and may ignore or
overwrite it. A token in the feed URL would end up in logs, and a signed app can't carry a URL per tester. With
`SURequireSignedFeed` the feed can't be rewritten per tester, so the enclosures are the same Worker paths for everyone.

`ASWebAuthenticationSession` opens the person's default browser if it supports web authentication sessions, or Safari,
with no entitlement, and hands the callback to the calling app's session alone, even when another app registers the
same scheme. RFC 8252 asks a native app for an external user agent and PKCE, and expects apps to share a private-use
scheme. The app already registers `osmates://` (ADR-0077). An HTTPS callback would need Associated Domains.

The keychain incident of 2026-11-04: a `SecItemDelete` by `kSecClassIdentity` plus a label ignored the label and
deleted every signing identity of the login keychain. `KeychainSecretStore` deleted by class, service and account.

`allowedChannels(for:)` named `beta` only while Include beta versions is on, so a build of `make release CHANNEL=beta`
got no beta until its tester turned the switch on.

While the beta is private, `curl` gets 401 from the gated routes, where
`appcast.sh` read the published appcast and looked for a published disk image. A Discord webhook takes a message
without a bot: `content` up to 2,000 characters, an embed's description up to 4,096, and `allowed_mentions`.

## Decision

1. **The feed comes from the build.** `OSMates/Info.plist`'s `SUFeedURL` is `$(OSMATES_FEED_URL)`, which
   `Configs/Shared.xcconfig` leaves empty. Only `make release` sets it, `https://osmates.com/beta/appcast.xml` while the
   beta is private, so no other build has a feed to read, in a test or anywhere. `SoftwareUpdater` starts Sparkle only
   with both `SUPublicEDKey` and `SUFeedURL`.
2. **Release addresses.** `make release` passes `OSMATES_FEED_URL` and `OSMATES_DOWNLOADS`,
   `https://osmates.com/beta/files/` while the beta is private, to `release.sh`, and `make sbom` and `make publish`
   pass `OSMATES_DOWNLOADS`. `release.sh`, `appcast.sh write`, `sbom.sh write` and `publish.sh` have no default and
   refuse downloads that don't end in `/`. `release.sh` first checks that both are https without a query, and that a
   release of the default channel uses neither of osmates.com's gated routes, which only a beta can connect to, and has
   its feed at `<downloads>appcast.xml`, where its Homebrew cask's livecheck reads it. The built app's `SUFeedURL` must
   be `OSMATES_FEED_URL`. The appcast's enclosures, the notes' SBOM, source and earlier-version links, the SBOM's
   download locations and the cask all follow `OSMATES_DOWNLOADS`.
3. **The bucket through R2's S3 API.** `scripts/release/r2.sh`, which `appcast.sh` and `publish.sh` source, checks
   `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY` and `R2_BUCKET` and the AWS CLI, and asks the bucket with
   `head-object`, or `get-object` into a file. A missing key is a missing object; any other error stops. `appcast.sh
   fetch` refuses a version whose disk image the bucket has and reads `appcast.xml` from it; `published` does the same
   for the release CI job; `write` takes the disk images for Sparkle's deltas from the bucket. `release.sh` takes the
   four values out of the build's environment, as it takes `SPARKLE_PRIVATE_KEY`, hands them to `appcast.sh` alone,
   and names any that is missing before it builds. The release CI's check job and Release step get the four
   secrets; the runner images' AWS CLI, or Homebrew's on the Mac runner, reads the bucket.
4. **The link.** On a beta build, Connect… runs `BetaAccount.link()`:
   - `BetaLink.random()`: a `state` and a PKCE verifier of 32 random bytes each in base64url, 43 characters, and the
     verifier's SHA-256 in base64url as the challenge (RFC 7636 S256);
   - `ASWebAuthenticationSession` (`SystemWebAuthentication`) opens `https://osmates.com/beta/app/authorize` with them
     and the callback `.customScheme("osmates")`, sharing the browser's cookies, so a tester signed in on osmates.com
     links without Discord asking again;
   - `BetaCallback` takes only `osmates://beta/linked` with exactly a state and one code (16 to 512 unreserved
     characters) or one of the two errors, no user, port or fragment;
   - a state other than the link's trades nothing (`stateMismatch`); `access_denied` and `temporarily_unavailable` say
     why; the page closed by the person says nothing;
   - `POST /beta/api/token` trades the code with the verifier; `invalid_grant` says the sign-in took too long,
     `slow_down` to wait, `invalid_request` and any other answer that the link failed;
   - the token, 16 to 512 unreserved characters, and the name, at most 100 characters with no control, format or
     separator character, are kept only when both pass.
   Disconnect runs `unlink()`: `DELETE /beta/api/token`, then the token is forgotten here whatever the site answered.
   A token the keychain can't read has its item deleted without the request; a keychain that keeps the token says so,
   and the Mac stays connected.
5. **The token in the keychain.** `KeychainSecretStore(service: "com.osmates.OSMates.beta")`, account `token`, a generic
   password in the login keychain, apart from the guest passwords' service. A delete searches by class, service and
   account with `kSecReturnRef` and `kSecReturnAttributes`, keeps the items whose own attributes have that service and
   account, and deletes each by `kSecValueRef` alone, never by class plus attributes and never `kSecClassIdentity`. The
   guest passwords' store deletes the same way.
6. **The site's API.** `URLSessionBetaService` uses an ephemeral session with no cookies, cache, credentials or
   redirects, 30 seconds a request, `OSMates/<version>` as the user agent, which the site keeps per token, and reads
   at most 4 KiB of an answer. The token goes in `OSMates-Beta-Token`, never `Authorization` or the URL. 401 is
   `notConnected`, 403 `notATester`, 429 `slowDown`, 503 `unavailable`; `/beta/api/me` must answer a name and one of
   the four states.
7. **Sparkle's header.** `SoftwareUpdater` drives Sparkle's `SPUUpdater` through the port `SparkleUpdater`, whose
   members the app's `StandardSparkleUpdater` forwards one for one (ADR-0083 point 5). The app delegate calls `start(betaToken:)` with
   the stored token, which sets `httpHeaders` to `["OSMates-Beta-Token": token]`, or nil without one, then calls
   `start()`. After a link, an unlink, a 401 from `/beta/api/me` or any refresh, `BetaModel` hands the
   keychain's token to `carry(betaToken:)`, which compares it with the header Sparkle has, not with an earlier read, so
   a launch that couldn't read the keychain gets its header at the next refresh; when they differ it sets the header
   again, or clears it, and calls `resetUpdateCycleAfterShortDelay()` once Sparkle runs. A 401 forgets the token here
   only while it is still the one stored, under the same lock as a link's store: a link may have stored another since.
8. **Beta builds take betas.** `UpdateChannels.allowed(includesBetaVersions:runningChannel:)` names `beta` when Include
   beta versions is on or when the running build's `OSMatesReleaseChannel` is `beta`. On a beta build the switch shows
   on, disabled, with "This beta gets the betas that come after it."
9. **What the person sees.** Only a build whose `OSMatesReleaseChannel` is `beta` makes a `BetaAccount`; every other
   build shows nothing new. Settings > Updates has a section and the welcome a Beta Updates part, both
   `BetaConnectionView` over `BetaModel`, which asks `/beta/api/me` each time they show, but not during a link or an
   unlink, and drops an answer that a link or an unlink overtook:
   - no token, or a 401: "Beta updates come to a Mac connected with your Discord account." and Connect…;
   - `active`: "Beta updates: connected as <name>" and Disconnect;
   - `rules`, `ended` and `unavailable` add "Accept the rules in the OSMates Discord server to get beta updates.",
     "Your beta access ended." and "Can't check your beta access right now."; a 403 reads as `ended`, a 503, no
     answer or a keychain that can't be read as `unavailable`, and the token stays;
   - a failed link says why under it.
   The welcome of a beta build that can send reports also asks testers to turn on Send crash reports, with the switch
   ADR-0126 put there, still off.
10. **The app's own links.** The library's `osmates://` handler drops `osmates://beta/linked` unread: the callback is
    the web session's. The `app-links` fuzz target reads every link through the callback's check beside the app's
    other readers: at most one takes a link, and a callback taken is the one its parts make again (ADR-0103).
11. **No secret is shown.** No description, error or log line holds the token, a code or the verifier.
12. **Tests never reach a keychain or the site.** Unit tests use `FakeSecretStore`, `FakeBetaService`,
    `FakeWebAuthentication` and `FakeSparkleUpdater`, and `URLSessionBetaServiceTests` `FakeBetaSite`, a
    `URLProtocol`. In a Debug build the launch argument `-TestBetaFolder <folder>` makes the app a beta whose
    osmates.com is that folder (`TestBeta`): `me.json` is `/beta/api/me`'s answer, `token` the keychain's, `forgotten`
    takes each unlink, and `-TestBetaAnswer` says how the browser ends: `code`, the default, `access_denied`,
    `temporarily_unavailable` or `cancel`.
13. **The release in Discord.** After Publish, the release CI job runs `make announce`, `scripts/release/announce.sh`, with
    the secret `DISCORD_RELEASES_WEBHOOK`, and says it skips while that is unset. It posts to `#releases`:
    - `content` "OSMates <version> is out.";
    - one embed titled "OSMates <version>", linked to `https://osmates.com/beta`, whose description is
      `docs/releases/<version>.md`, whole when it fits, else cut before the last heading outside a code block that
      keeps it and "Full notes in the update window." within 4,096 bytes (never fewer characters), else at a line;
    - `allowed_mentions` `{"parse": []}`, so `@everyone` in notes stays text.
    The webhook's URL must be a Discord webhook's, and reaches `curl` through a config on a pipe, never a command line
    or the log; `?wait=true` makes Discord say why it refused. The step continues on error: a refused post leaves the
    release published and `site` moved, and `make announce` posts it again. The first release, made on a Mac, is
    announced there with `make announce` after its `make publish`: its tag skips the release job, Announce with it.
14. **A beta's update in the release suite.** `IntegrationTests.ReleaseInstall`'s `updatesThroughSparkle` and
    `anUpdateGoesOnWithADownload` read the gated feed when `OSMATES_RELEASE_PREVIOUS_DMG` is a beta. With
    `OSMATES_RELEASE_BETA_SIGN_IN` set, the suite clicks Connect… in the guest's Settings > Updates, prints that it
    waits, and gives the person at the Mac 15 minutes to sign in as a tester in the guest's browser, in the machine's
    window, until the pane says "Beta updates: connected as"; only then does it check for updates. Without it, the
    suite stops there and names the setting. No credential passes through the suite, and nothing reads a keychain.

## Consequences

- A beta build checks the gated feed. Until its tester connects it, Sparkle's checks get 401: background checks fail
  silently, Check for Updates… shows Sparkle's generic error, and Settings > Updates offers Connect….
- Removing `Beta` answers 403 within 10 minutes. Settings says the access ended, the token stays, and giving the role
  back within 30 days restores updates without connecting again.
- Copies installed and disk images downloaded can't be revoked; that needs licensing, which the free beta leaves out.
- A release needs the R2 secrets to build, not only to publish, and the release CI's check job needs them too.
- `make release` without `CHANNEL=beta` stops while the Makefile's addresses are the gated ones. The first public
  release sets `OSMATES_FEED_URL` and `OSMATES_DOWNLOADS` to its public feed and files, and decides how beta builds
  move to it (both feeds, or one last beta with `feedURLStringForUpdater:`).
- A beta's welcome is one part longer.
- The guest passwords' deletes find and delete each item by its reference.

## Alternatives

- Help > Report a Problem, a diagnostics upload, `OSMatesFeedbackURL` and a staff webhook: they are outside this decision.
- The token in `Authorization` or the feed's URL: reserved by URLSession, or written to logs.
- `feedURLStringForUpdater:`: needed only once a public feed sits beside the gated one.
- An HTTPS callback: Associated Domains.
- A token or a device code shown on the page: another app on the scheme could take a deep link, and a code means
  typing and polling.
- An ephemeral web session: the tester would sign in to Discord again at every link.
- The data-protection keychain: an access group, which the app doesn't need for one item.
- `curl` with the token for the release's reads: the release has no tester's token, and the bucket is the source.
- A `--channel` argument to `announce.sh`: the message names the version; testers see every release in `#releases`.

## Amendments

- This decision changes points 3, 5, 6, 7 and 8 of [ADR-0083](0083-notarized-releases-and-sparkle-updates.md), in place: `SUFeedURL` is
  the build setting `OSMATES_FEED_URL`, which only `make release` sets and the release checks; an app without a feed
  never starts its updater; a beta's requests carry its Mac's token; a beta build takes the beta channel without
  Include beta versions; the release reads the bucket through R2's S3 API and names the files under
  `OSMATES_DOWNLOADS`; the CI job gives the check job and the Release step the R2 secrets and posts to Discord
  after Publish;
- This decision changes point 6 of [ADR-0092](0092-publishing-docs-with-each-release.md), in place:
  `appcast.sh published` finds the disk image and the appcast in the bucket, not on `downloads.osmates.com`;
- This decision changes point 8 of [ADR-0094](0094-snapshots-before-machine-version-changes.md), in place: the notes'
  earlier version is under `OSMATES_DOWNLOADS`, which a tester opens signed in at osmates.com;
- the consequence of [ADR-0087](0087-open-source-notices-and-sbom.md) that the first DMG outside waits for a public
  repository: testers get gated DMGs while it stays private;
- This decision changes points 8, 9 and 11 of [ADR-0127](0127-command-line-installation-and-homebrew-cask.md), in place:
  `release.sh` has no downloads of its own and hands the cask its `OSMATES_DOWNLOADS`, and a release of the default
  channel has its feed at `<downloads>appcast.xml`, which the cask's livecheck reads.
- Points 8 and 9 are amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-07), and point 9's words by the beta's channels (#213, 2026-11-08): on a beta build Settings > Updates shows no Include beta versions, only a Beta Updates section whose
  footer says "This beta gets the betas that come after it."; the welcome's Updates section has the same part.
  `BetaConnectionView` lives in `OSMatesInterface/Settings` with its words as form rows: "Connected as <name>" with
  Disconnect…, which asks "Disconnect beta updates?" ("This Mac gets no beta update until you connect it again."), and
  `rules` reads "Accept the Discord server's rules to get beta updates.".
- The context's free beta and the consequence on revoking copies are amended by
  [ADR-0164](0164-free-pro-and-team-editions.md) on 2026-11-11: access to the beta through Discord stays free, but
  selling starts once the account service is ready, during the beta too. A beta build that carries the account client
  follows the editions and its account's licence, and a tester gets no plan of their own. Copies without the account
  client still can't be revoked.

Tests: `UpdatesUITests`, `OnboardingUITests`, `SettingsWordsTests.theBetaConnectionSaysWhatToDo`, `AppSettingsScreenshots.updates`, `UpdatesUITests.testDisconnectAsksFirst`, `BetaTests`, `BetaAccountTests`, `URLSessionBetaServiceTests`, `KeychainSecretStoreTests`, `SoftwareUpdaterTests`, `BetaModelTests`, `PresentationFuzzTests`, `UpdateChannelsTests`, `ReleaseNotesTests`, `UpdatesUITests.testBetaUpdatesShowTheConnection`, `OnboardingUITests.testABetaConnectsFromTheWelcome`, `ReleaseInstallTests`, `BetaAccountTests.access_denied`, `BetaAccountTests.temporarily_unavailable`, `BetaAccountTests.invalid_grant`, `BetaAccountTests.slow_down`, `BetaAccountTests.invalid_request`, `testBetaUpdatesOfAForgottenMacOfferConnect`, `testBetaUpdatesSayWhyALinkFailed`, `anExpiredLeaseDoesNotHoldTheInput`, `givesUpOnAFirewallThatDoesNotAnswer`, `theViewsTimeDoesNotAddUp`, `waitsUpTo5SecondsForTheTrailBeforeRefusingAnAgent`, `keysThenAMoveKeepTheirOrderWhileTheKeyboardWakes`, `rules`, `published`, `write`, `aGuestHeldMidTextGetsItsKeysInOrder`, `scripts/test/test-release.sh`, `scripts/test/test-appcast.sh`, `scripts/test/test-announce.sh`, `scripts/test/test-cask.sh`, `connectsABeta()`.
