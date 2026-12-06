---
status: accepted
date: 2026-11-26
---

# ADR-0212: The official app signs in to its account in osmatesd and trusts only the entitlement keys it carries

## Context

[ADR-0164](0164-free-pro-and-team-editions.md) put the edition behind one port in osmatesd and left the account client
to the private package. The account service now exists for OSMates at `account.osmates.com` (sign-in, consent, Macs,
billing) and `api.osmates.com` (devices, the entitlement, prices). These decisions shape the client:

- Signing in to an account replaces any typed key. Free needs no account, and a Mac that isn't signed in sends nothing
  to the account service.
- Pro is bought once per person for three Macs, with a year of updates and a renewal. Team is Pro for each named
  seat, and each seat holder's account has three Macs too.
- A renewal can be bought any time. It adds a year of updates from the later of the current end and the payment date.
  One paid after the year ended pays for no time missed: a release dated between that end and the payment does not
  run as Pro (decided 2026-11-28).
- People sign in in the browser, with an email code or link, a passkey or GitHub.
- A Mac without internet activates with a file made for its machine ID. A Mac without a browser, reached over SSH,
  signs in with a printed code.
- No trial. A refused action offers See Plans and Account Settings and nothing else. No badge, countdown or nag.
- The account client and every token stay out of the app, the command line, osmates-remoted and the worker. Only
  osmatesd carries the private package (`scripts/release/release.sh`).
- osmatesd is a per-user LaunchAgent. Its login-keychain items follow its code signature, and no target has a keychain
  access group or a provisioning profile, so the data protection keychain is out of reach
  ([ADR-0154](0154-beta-updates-and-release-announcements.md) point 5).
- A Mac's own clock decided `validThrough` (`Entitlement.inForce`), and a person can set that clock back.
- A Pro license keeps every release dated within its year for good. An old build that is never updated still has to
  verify the account's word for as long as it runs.

## Decision

1. **Who does what.**
   - osmatesd is the only process that talks to the account service, and the only one that holds the PKCE verifier,
     the tokens, the entitlement cache and the trusted clock. That code lives in the private package, behind MIT ports.
   - The app runs only the browser step and shows Settings > Account.
   - The command line asks osmatesd.
   - MCP reads only the edition, as before.
2. **The ports** (`OSMatesApplication/Ports/AccountService.swift`):
   - `AccountService` answers, each request throwing since over XPC it may not reach osmatesd:
     - `accountStatus()`, from memory and disk only
     - `beginBrowserSignIn()`, `finishBrowserSignIn(_:callback:)`
     - `beginDeviceCode()`, `deviceCodeOutcome(_:waitingUpTo:)`, `cancelSignIn(_:)`
     - `signOut(removingThisMac:)`
     - `macs()`, `removeMac(_:)`, `refresh()`, `importFile(_:)`
   - `OfficialAccount` is an `EditionSource` and an `AccountService` with a `changes` stream. `EditionSource` keeps its
     one method.
   - `AccountContext` hands the private package what it needs: the `EditionBuild`, a `ReplaceableSecretStore`, a
     `HostIdentity`, its folder (`~/Library/Application Support/OSMates/Account`, mode 0700), a clock, a log, and
     `teamReports`, the MIT reporter that builds and keeps a Mac's report to its team
     ([ADR-0239](0239-macs-report-to-their-team.md)).
   - `UnavailableAccount` stands in when the build has no private package. It answers `notInThisBuild` and refuses the
     rest with `accountUnavailable`.
   - osmatesd composes the edition from `EditionSources.choose(for:official:)` and the account from the same official
     value. Each `changes` element calls `VirtualMachineSupervisor.editionChanged()`, which hands on waiting starts at
     once.
   - The domain values (`OSMatesDomain/Account.swift`) hold no token or verifier: `AccountStatus`, `AccountMac`,
     `AccountFlowID`, `BrowserCallback`, `AccountBrowserSignIn`, `AccountDeviceCode`, `AccountDeviceCodeOutcome`, and
     the problems of a sign-in and of a file.
3. **The seam.** `OfficialEdition.account(_ context: AccountContext) -> (any OfficialAccount)?` returns
   `OSMatesPro.account(context)` under `OSMATES_OFFICIAL_EDITION`, and nil otherwise.
4. **The machine ID.**
   - `HostIdentity` (`SystemHostIdentity` in `OSMatesPlatform`) reads `kIOPlatformUUIDKey` of `IOPlatformExpertDevice`
     through IOKit.
   - It answers `HKDF<SHA256>` (RFC 5869) over the UUID's 16 bytes, with info `com.osmates.machine-id` and 32 bytes out,
     as 64 lowercase hex characters. The computer name comes from `SCDynamicStoreCopyComputerName`.
   - The UUID itself never leaves the Mac, and words name the result "an identifier derived from the Mac's hardware
     UUID".
   - Every macOS user of one Mac gets the same ID. Two users signed in to one account share one of its Macs.
5. **Browser sign-in.**
   - Client `osmates-macos`, public, with PKCE `S256` (RFC 7636) and scopes `offline_access app`.
   - The issuer and endpoints come from the authorization server metadata of RFC 8414 at
     `/.well-known/oauth-authorization-server`, read again after a day. It must name the issuer exactly (section 3.3),
     offer `code` and `S256`, and say it sends `iss` (RFC 9207). OSMates serves no OpenID document.
   - osmatesd makes a 32-byte `state` and the verifier with `SecRandomCopyBytes`, keeps them in memory for 10 minutes
     and returns an `AccountBrowserSignIn`: the flow, the authorization URL, and the `BrowserCallback` the session
     waits for. The request carries the Mac's name, the app's version and the macOS version.
   - The redirect is the claimed address `https://account.osmates.com/oauth/callback/macos` (RFC 8252 section 7.2) when
     the app's signature names `webcredentials:account.osmates.com` in its associated domains, and otherwise the
     private-use scheme `com.osmates:/oauth/callback` (section 7.1). The service takes both.
   - The app hands the `BrowserCallback` to `WebAuthentication.authenticate(at:callback:)`, which
     `SystemWebAuthentication` runs as an `ASWebAuthenticationSession` with `.https(host:path:)` or `.customScheme(_:)`,
     and hands the address it answered at back to osmatesd unread.
   - osmatesd parses that address strictly: at the flow's redirect exactly, no user, port or fragment, each name once,
     `state` and `iss`, and a `code` or an `error`. `state` must match, and so must `iss`. A flow takes one answer, and
     only then is the code redeemed.
6. **Printed-code sign-in.**
   - `osmates account sign-in` uses the browser flow, through the app link `osmates://account/sign-in`, when it runs in
     the person's session at the Mac's screen. Over SSH, or with `--device`, it uses the device authorization grant
     (RFC 8628).
   - With the grant, osmatesd starts the flow and owns its polling task until a final state. The verification page
     must be on the account host, and `verification_uri_complete` is never used. It polls at `interval`, adds 5 seconds
     on `slow_down`, doubles the wait after a failed connection, a 429 or a 5xx up to 60 seconds, and stops on
     `access_denied`, `expired_token`, any other error, or 2 minutes past the code's expiry.
   - `deviceCodeOutcome` only observes that task, so a cut connection never drops tokens the server has issued.
     `cancelSignIn` alone ends it.
   - The command line prints only the page and the code. The page asks the person to match the code, and labels the
     Mac's name as the device reported it.
7. **Tokens.**
   - The refresh token is a generic password in the login keychain: service `com.osmates.OSMates.account`, account
     `refresh-token`.
     - It is found by its attributes, then read, replaced or deleted only through `kSecValueRef`.
       `KeychainSecretStore` gains `replaceSecret`, which updates the item in place, so a rotation never deletes the
       only copy first. The private package reaches it only through `ReplaceableSecretStore` and makes no keychain call.
     - Searches ask for no user interface. A keychain that refuses (`errSecInteractionNotAllowed`, or a locked login
       keychain on a Mac reached only over SSH) ends a sign-in with `accountKeychainUnavailable` and revokes the new
       family. Later, it keeps the cached entitlement until it expires and shows `keychainUnavailable`. A rotated token
       the keychain won't take stays in memory until it does.
   - The access token stays in memory. One refresh runs at a time, and every refresh rotates the refresh token, with
     reuse detection on the server (RFC 9700 section 2.2.2).
   - Tokens are bearer tokens, without proof-of-possession binding (RFC 9449). The entitlement is bound to the machine
     ID instead, and a copied refresh token gives no deletion, email change or billing. DPoP for `osmates-macos` comes
     before the first public release, in its own decision.
   - After sign-in: the refresh token is stored, `POST /v2/devices` registers the Mac and binds the family to it, a
     refresh gives an access token that carries `dev`, then `POST /v2/devices/{id}/entitlement`, `GET /v2/me` and
     `GET /v2/devices`.
   - Sign-out runs in this order:
     1. Remove this Mac, when asked.
     2. Revoke the refresh token (RFC 7009).
     3. Delete the keychain item by reference and the online entitlement, whatever the server answered. An
        activation file stays.
     A removal or revocation that failed is `revokeFailed` in `AccountStatus`, never an error, so a person can sign
     out offline.
8. **The network.**
   - One ephemeral `URLSession` for both hosts: no cookies or cache, no redirect followed, 30-second timeouts, answers
     read up to 64 KiB, user agent `OSMates/<version>`.
   - Tokens never go in a URL, log, error or the audit trail.
   - The `/v2` client is generated with swift-openapi-generator from a pinned copy of the service's published OpenAPI
     document, whose SHA-256 is recorded beside it and checked by a test. The code is generated ahead of time, since
     `xcodebuild` runs no package plugin it wasn't told to trust.
   - osmatesd of the official app links swift-openapi-runtime, swift-openapi-urlsession and swift-http-types, and
     swift-collections' `DequeModule` through the transport. The three join `ThirdParty` with `officialAppOnly`, so
     only a build that carries the license agreement names them in its SPDX document. The generator runs at
     development time only and is no component.
9. **The entitlement.** A JWS in compact form (RFC 7515), at most 16 KiB, without base64 padding, and with no
   duplicate member name in its header or claims. The checks, in the order the service's vectors name them:
   1. `alg` is `Ed25519`, the fully specified algorithm of RFC 9864.
   2. `typ` is `vnd.osmates.entitlement+jwt` (RFC 8725 section 3.11), compared without case, `application/` optional
      (RFC 7515 section 4.1.9).
   3. No `crit` header.
   4. The `kid` is not revoked.
   5. The `kid` names a key the build carries.
   6. The signature, with CryptoKit's `Curve25519.Signing.PublicKey`.
   7. `iss` is `https://api.osmates.com`.
   8. `aud` holds `osmates-app`.
   9. `mid` is this Mac's machine ID.
   10. `nbf` and `iat` are no more than 5 minutes ahead of the trusted clock.
   11. `exp` is after it.
   12. `exp` minus `iat` is at most 14 days online, or 366 days with `offline`.
   13. Each license's `update_windows`, when present, is a non-empty list of `[from, until]` pairs, `from` at or before
       `until`, each `from` after the `until` before it.
   - Checks 10 to 13 run again at each use of a token read from disk.
   - **Keys:**
     - `Resources/entitlement-keys.json` in the private package is a JWK Set (RFC 7517) of the current and the next key,
       compiled into the code, and each `kid` is its RFC 7638 thumbprint, which a test checks. A retired key carries
       `retired_at` and verifies for 366 days and 5 minutes after it.
     - A revoked `kid` list is compiled in.
     - The build never trusts a key it fetched.
     - The service signs with keys held in a key management service that never exports them.
     - A rotation switches signing to the next key, which every build already carries, and retires the current one. The
       release after it brings a new next key, and after a compromise it lists the old `kid` as revoked.
     - A build older than two rotations stops verifying until it is updated.
     - The set holds the service's two production keys, which AWS KMS keeps. A build without `DEBUG` that finds a
       test key in it verifies nothing and runs Free.
   - **Mapping to an `Entitlement`,** at each check and with no network:
     - `features` from the `licenses` that are live at the trusted clock and cover this release: no `update_windows`,
       or a window with `from` at or before the release's date and `until` at or after it. A license's first window
       starts at 0, so a release dated before the purchase is covered. A renewal paid after the year ended leaves a
       gap whose releases get no features from that license. Codes this build doesn't know are left out and logged.
     - edition `team` when a feature is Team's own, `pro` when any is left, and `free` otherwise, with basis `account`
     - `updateWindows` are the windows of the licenses that grant a feature, merged where they meet, when every one of
       them has some; `updatesThrough` is the last one's end, derived and never stored, and `validThrough` is `exp`
     - Free with `releaseAfterUpdates` or `releaseBetweenUpdates` when the release is dated after the last window or
       between two, and with `releaseBeforeListedUpdates` when it is dated before the first, which happens only when
       the token left a license's oldest window out
     - `renewalPrice` is the `discounted_amount` and `currency` of the first plan of `kind` `renewal` in
       `GET /v2/pricing` for the plan of a license with windows, in the currency's minor units; none when the prices
       list no renewal or the call fails
10. **The trusted clock.**
    - A mark is kept in the private package's folder.
    - It rises only from times the service vouches for: a verified `iat`, or the `Date` of an answer from the account
      hosts. One token moves it at most 5 minutes ahead. While osmatesd runs, the time elapsed on `ContinuousClock`
      since the last rise is added, and the mark is saved at each check and every 10 minutes.
    - The effective now is the later of the Mac's clock and the mark. Setting the clock back gains only the time
      osmatesd was not running. A clock wrongly set forward and later corrected leaves no lasting lapse, since the
      Mac's own clock never raises the mark.
11. **Refresh.**
    - `NSBackgroundActivityScheduler` (`com.osmates.OSMates.account.refresh`, every 24 hours with an hour's tolerance,
      utility). There is also a refresh at launch once the token's `refresh_after` has passed, and when `NWPathMonitor`
      reports the network back after a failure.
    - A failure tries again after 1 minute, doubling up to 1 hour, or after `Retry-After` when that is later.
    - Order: token refresh, `POST /v2/devices` only when the Mac is new or its name or versions changed, the
      entitlement, `GET /v2/pricing` without the access token when a live license has update windows, then
      `GET /v2/me` and `GET /v2/devices`, and last, on an install its organization asks to report, the team's
      request, standing or report with the same access token ([ADR-0239](0239-macs-report-to-their-team.md) point
      10). The team's part fails on its own and tries again on its own backoff, so the account's word never waits
      for it.
    - The cache keeps `entitlement.jwt`, `offline.jwt` and `state.json`, each replaced whole at 0600 and verified again
      on load. No token goes in `state.json`. The valid token with the latest `iat` answers.
    - The service's answers:

      | Answer | Result |
      | --- | --- |
      | `invalid_grant` on refresh, or 403 `device_revoked` | tokens and online entitlement deleted, signed out, Free with `removedFromAccount`; an activation file stays |
      | 409 `device_limit_reached` | Free with `macLimit`, naming the Macs that hold the places |
      | 403 `account_locked` | Free with `accountLocked` |
      | a failed connection, 429 or 5xx | the cached entitlement holds until its `exp`; `unreachable(since:)` |
12. **Offline activation.**
    - Settings > Account and `osmates account machine-id` show the machine ID.
    - The person makes a file for it at account.osmates.com, carries it over, and imports it with Import Activation
      File… or `osmates account import <file>`.
    - The file is the entitlement with `offline` set, at most 16 KiB, served as `application/jwt` and named
      `osmates-offline-<12 hex>.jwt`. White space around the token is left out.
    - It lasts up to a year for Pro. For Team it lasts at most 30 days, and the member can make a new one while they
      keep the seat. The Mac holds one of the account's three places until the account removes it, which it can't do
      before the file ends.
    - A file made more than 5 minutes ahead of the trusted clock is refused as damaged. A file for another Mac, one
      that ran out and one that isn't an OSMates activation file each get their own refusal. A newer file replaces the
      one before, and signing out keeps it.
    - Its parser, the callback's and the entitlement's are in the threat model and have fuzz targets in the private
      package, on the harness of [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md).
13. **Lapses.** `EditionLapse` gains:
    - `macLimit(holders:)`: the account's three Macs are in use
    - `removedFromAccount(on:)`: the service refused this Mac's refresh token after a removal, a lock or a reuse
    - `accountLocked`
    - `releaseBetweenUpdates(ended:renewed:)`: this release is dated between a year of updates and a renewal paid after
      it ended, which renewing again doesn't change
    - `releaseBeforeListedUpdates(from:)`: this release is dated before the oldest year of updates the token lists,
      which renewing doesn't change either
    Each has its standing and suggestion words. A refusal on such a Mac offers Account Settings first, as on a Mac
    whose Pro lapsed. A network failure keeps the cached word until it expires.
14. **The XPC surface** (`OSMatesContracts`):
    - **Requests:**
      - `account`, `accountMacs`, `deviceCodeOutcome` and `teamReport`, the pending report to the team and its state
        ([ADR-0239](0239-macs-report-to-their-team.md)): read-only
      - `beginBrowserSignIn` and `finishBrowserSignIn`: for the app only
      - `beginDeviceCode`, `cancelSignIn`, `signOutAccount`, `removeAccountMac`, `refreshAccount` and
        `importAccountFile`
    - **Callers:** the app and the person. An agent's session gets none of them and keeps `edition`.
    - **The trail** records sign-in, sign-out, a Mac removed and an import, with the account's ID only.
15. **Settings > Account.**
    - Signed out: the edition, Sign In…, See Plans and Activate Without Internet….
    - Signed in:
      - the address and the plan, with the teams whose seat the person holds
      - the year of updates and how long the account's word holds
      - this Mac as one of three, and a Macs… sheet
      - Manage Account, Check Now and the time the account last confirmed this Mac
      - Sign Out…, with "Also remove this Mac from the account", disabled while an activation file holds this Mac
    - A problem is one footer line.
    - A build without the private package says it has no account sign-in.
    - The footer of a Team feature says "Requires OSMates Team."
16. **The command line.**
    - `osmates account [--json]`, `sign-in [--device]`, `sign-out [--remove-this-mac]`, `macs [--json]`,
      `remove-mac <name-or-id>`, `refresh`, `machine-id`, `import <file>` and `report [--json]`, the report to the
      team the organization names, exactly as it goes ([ADR-0239](0239-macs-report-to-their-team.md)).
    - Each has a generated schema, and each answers `accountUnavailable` in a build without the private package.
17. **Errors** ([ADR-0104](0104-shared-errors-and-recovery-actions.md)):
    - `accountUnavailable`
    - `accountSignInFailed(reason)`
    - `accountUnreachable`
    - `accountKeychainUnavailable`
    - `accountMacLimit`
    - `accountMacHeldOffline`
    - `accountSignInRequired`
    - `accountFileRefused(reason)`
    The words name no command or tool, and the SDKs map them.
18. **What leaves a signed-in Mac:**
    - In the browser at sign-in: what the person types, the client ID, the Mac's name and the app and macOS versions.
      A printed code sends the same without what the person types.
    - After sign-in, and when they change: the machine ID, `macos`, the computer name, and the app and macOS versions.
    - Daily: the refresh token, the access token and this Mac's ID on the account, and the app and macOS versions,
      with the IP address any HTTPS request carries.
    - On an install whose organization's `OrganizationTeam` names a team the account holds a seat in: the request to
      report, with the version of the notice the person was shown, its standing while it waits, its withdrawal at
      sign-out or once the key names another team or none, and once an admin of the team approved it, one report a
      day ([ADR-0239](0239-macs-report-to-their-team.md) points 5 and 10). Before any of it, the API's RFC 9728
      metadata, read without a token. A report holds enums, versions, counts and opaque identifiers, and never a
      machine's name, a path or a guest's words.
    - Nothing else about machines or guests, and nothing about usage, features in use or crashes.
    - A Mac that isn't signed in sends nothing, and an activation file needs no network.
    - The guide, the agreement and osmates.com's privacy page say so.
19. **Official builds and their tests.**
    - Nothing is sold while the beta is private. Until the first release that sells, every beta is built without the
      private package, which a version before 1.0.0 allows.
    - In a checkout with the package, `IntegrationEnvironment` sets a Pro `TestEdition` for the Debug suites that use
      Pro features.
    - The release soak imports an activation file made for its Mac, so no test writes the login keychain.
    - A Debug-only `TestAccount` key names an `AccountStatus` for UI tests, and `release.sh` refuses a Release build
      that reads it.
    - Before the first release that sells, `release.sh` checks for the official app that the service's prices list
      every `EditionFeature` code in `docs/reference/edition-features.json`.
20. **Earlier decisions.**
    - **[ADR-0164](0164-free-pro-and-team-editions.md) is accepted** with the amendments it records on 2026-11-26,
      2026-11-27 and 2026-11-28.
    - **[ADR-0141](0141-license-files-and-payment-messages-removed.md)** is accepted.
    - **[ADR-0150](0150-local-mcp-over-authenticated-http.md)**'s mention of the withdrawn licensing module's release
      check is amended away.
    - **[ADR-0154](0154-beta-updates-and-release-announcements.md)**'s beta link stays as it is and is not the account.

## Consequences

- Only osmatesd holds anything that proves an account. A token copied off the Mac fails `mid` elsewhere.
- **Forging or extending an entitlement is out of reach for:**
  - a local proxy with a root the person installed
  - a clock set back
  - a file copied from another Mac
  A patched build remains possible, as the agreement says.
- **Delays:**
  - A Mac removed from its account drops to Free at its next refresh, within a day and an hour of the removal.
  - A Mac that blocks the network keeps the account's word for at most 14 days.
  - An activation file runs to its date: at most a year for Pro and at most 30 days for Team.
- **Losses:**
  - An expired login keychain session, or a Mac nobody has logged in to, cannot sign in until someone logs in at it.
    An activation file works there.
  - Old builds keep trusting a key revoked after a compromise until they update. Builds older than two rotations need
    an update to verify again.
  - Until the app has an associated domain, the browser answers at the private-use scheme, which the session alone
    receives.
  - The release's check of the service's prices waits for the first release that sells.
  - A token cut to fit the service's 4096-byte signing budget leaves out a license's oldest window, and a release
    dated in it gets nothing from that license. It runs Free with `releaseBeforeListedUpdates`.
- **Builds from source** send nothing and show no sign-in, a team's report included. A Mac that isn't signed in sends
  nothing, and a signed-in Mac sends its team a report only once an admin of the team approved it
  ([ADR-0239](0239-macs-report-to-their-team.md)).

## Alternatives

- **Trusting keys fetched from the service's key list:** a local TLS proxy could serve its own key and entitlement, and
  the key would then stay cached.
- **A root key that signs a list of entitlement keys:** more machinery for a key that never leaves its key service and
  is not rotated on a schedule.
- **Proof-of-possession tokens (RFC 9449) with a Secure Enclave key now:** they need proof checks at the token endpoint
  and on every API call, which the service does not make yet. They come before the first public release, server
  first.
- **The data protection keychain:** it needs a keychain access group and a provisioning profile, which no target has
  ([ADR-0154](0154-beta-updates-and-release-announcements.md)).
- **A Secure Enclave key sealing a token file:** any process of the same user could ask the enclave to open it, so it
  protects less than an item whose access follows osmatesd's signature.
- **Sign-in in the app with the tokens handed to osmatesd:** the app would hold tokens, and the private package would
  need code in the app, which releases forbid.
- **Loopback redirects for the command line:** they need a browser on the same Mac, which a Mac reached over SSH lacks.
- **Request and answer files for offline activation:** more steps and no gain over a file made for a typed machine ID.
- **An HMAC over the UUID keyed with a public label:** no secret, so it is not a keyed hash. HKDF with an info label
  says what it is.
- **The Mac's own clock raising the trusted mark:** a clock wrongly set forward would hold every token expired until
  that date.
- **OpenID Connect Discovery:** the client takes no ID token, and the service serves only RFC 8414's metadata for it.
- **A trial:** decided against on 2026-11-09.

## Amendments

- On 2026-11-29, point 5, the context's line on provisioning profiles and the consequence on the private-use scheme are
  amended: the official app's release claims the account host's associated domains, so its sign-in comes back at the
  claimed address.
  - The release signs the app with `com.apple.developer.associated-domains` holding
    `webcredentials:account.osmates.com` and `applinks:account.osmates.com` (`OSMates/OSMatesOfficial.entitlements`),
    and embeds the Developer ID profile `OSMates Developer ID` of the App ID `com.osmates.OSMates`, which allows them.
    The App ID needs the Enhanced Security capability too: Xcode refuses a profile without its entitlements for a target
    that claims them ([ADR-0181](0181-enhanced-security-for-mac-programs.md)). The service's
    `apple-app-site-association` names the app for both, `applinks` for `/oauth/callback/macos` alone.
  - `Configs/Shared.xcconfig` leaves `OSMATES_APP_PROFILE` empty and sets `OSMATES_APP_ENTITLEMENTS` to
    `OSMates/OSMates.entitlements`. `scripts/release/release.sh` sets both on the official app's archive alone and maps
    the app to the profile in its export, as it does for the worker
    ([ADR-0191](0191-usb-devices-of-the-mac-in-virtualization-machines.md)). macOS refuses to launch an app whose
    restricted entitlement no profile allows, so Debug builds, builds from source and a beta without the private
    package carry neither, and their sign-in comes back at `com.osmates:/oauth/callback`.
  - Before building, `make release` stops for the official app unless exactly one installed profile has that name and
    it is a Developer ID profile of team D7HJ5TFYCU for that App ID, not expired, allowing both domains and Enhanced
    Security's entitlements, with the certificate of the keychain's Developer ID Application identity. The worker's
    profile is checked for Enhanced Security's entitlements too. After the export it stops unless the official app
    embeds that profile and each slice claims exactly the two domains. It also stops when a beta without the private
    package carries the profile or the domains, and when a bundle other than the app and the worker carries a profile.
    The release job installs the profile from the secret `APP_PROVISIONING_PROFILE`.
  - osmatesd reads the domains from the signature of the app that holds it, unchecked, since either address is the
    service's own.
  - The context's line reads: osmatesd has no keychain access group or provisioning profile. The app's profile doesn't
    change where the tokens live, so point 7 and the alternative on the data protection keychain stand.
- On 2026-11-30, the context's first line and its line on how people sign in, points 5, 7, 12, 18 and 19, the
  amendment of 2026-11-29 and the alternative on proof-of-possession tokens are amended: OSMates signs in to the
  TablePro Account, decided on 2026-11-29. [ADR-0164](0164-free-pro-and-team-editions.md)'s amendment of 2026-11-28
  is amended with them.
  - One account per person serves both products: the TablePro Account at `account.tablepro.app`, for the long term. It
    is the issuer, `https://account.tablepro.app`, and holds sign-in, consent, the Macs and billing. `api.osmates.com`
    stays OSMates' API. The client is still `osmates-macos`, with the scopes `offline_access app`.
  - The context's line on signing in reads: people sign in in the browser, with an email code or link, a passkey,
    GitHub, Google or Apple. The TablePro Account offers each on every sign-in, whatever the product.
  - Every authorization, token and device authorization request names `https://api.osmates.com` as its `resource`
    (RFC 8707), so an access token's `aud` is OSMates' API. The metadata must also list `ES256` in
    `dpop_signing_alg_values_supported`. The account host serves an OpenID document for other apps, and this client
    reads only the RFC 8414 metadata.
  - Point 5: the claimed redirect is `https://account.tablepro.app/oauth/callback/osmates-macos`. Each app on the
    shared host claims `/oauth/callback/<client_id>` (RFC 8252 section 7.2). The release claims
    `webcredentials:account.tablepro.app` and `applinks:account.tablepro.app`, and the account host's
    `apple-app-site-association` names the app under `applinks` for that path alone. `com.osmates:/oauth/callback`
    stays the redirect of every other build. The device page is on the same host.
  - Point 7: tokens are bound to a key with DPoP (RFC 9449), not bearer tokens. Each sign-in makes a P-256 key, in the
    Secure Enclave on a Mac that has one and in software on one that doesn't, such as a virtual machine. Every token
    request and every `/v2` call with the access token carries a proof, and a token answer must say `DPoP`.
    `GET /v2/pricing` takes neither the token nor a proof. The service refuses `osmates-macos` without a proof, and
    `api.osmates.com` refuses its tokens without `cnf.jkt`. That takes the alternative on proof-of-possession tokens
    now: the account host checks proofs for the first build that signs in to it. The service ends a sign-in a year
    after it began.
  - Point 7: the keychain item holds the issuer, the refresh token and the DPoP key: the Secure Enclave's wrapped key,
    or the software key. An item of another issuer, one that doesn't read, or one whose key this Mac can't use signs
    the Mac out here alone: nothing is sent or revoked, and the item and the online entitlement are deleted. Nothing is
    released, so no stored token is carried over.
  - Entitlements don't change: their `iss`, `aud`, `typ`, the keys the build carries and the service's vectors stay as
    they are. An activation file made before keeps verifying, the release soak's file included.
  - Point 12: the person makes the file on the TablePro Account, in Devices > Create offline file.
  - Point 18: each token request and each `/v2` call with the access token also sends a DPoP proof, signed with this
    sign-in's key and carrying its public half. The private half never leaves the Mac. The guide and the agreement
    list it.
  - The app, the command line and the errors call the account the TablePro Account. Words that have an `AccountStatus`
    name the host of its `manageURL`, which the private package takes from its endpoints and reports signed in or
    out, so the activation file's words name it too. Manage Account and the command line's manage line show only
    signed in. Other words name no host.
  - Point 19's first line reads: nothing is sold while the beta is private. The beta waits for the TablePro Account:
    its first build carries the private package, signs in to the TablePro Account and is soaked again. No build that
    names `account.osmates.com` ships.
- On 2026-12-01 no GitHub Actions job makes releases, so no release job installs the official app's profile from
  `APP_PROVISIONING_PROFILE`: the Mac that releases has it installed.
- Amended by [ADR-0216](0216-one-public-appcast-for-both-channels.md) on 2026-12-03: the beta link of [ADR-0154](0154-beta-updates-and-release-announcements.md) is
  gone; `WebAuthentication`, `SystemWebAuthentication` and `BrowserCallback.customScheme` serve the account's sign-in
  alone.
- The amendment of 2026-11-29 is amended on 2026-12-03 with [ADR-0077](0077-agent-permissions-approvals-and-leases.md)
  point 8: the official app also claims `applinks:osmates.com`, for agents' question links, under the same profile.
  `make release` checks that each slice claims exactly the three domains, and stops for the official app unless
  osmates.com's `apple-app-site-association` names it for `/approval/`.
- Points 9 and 19 are amended by [ADR-0222](0222-pro-early-access-before-one-point-zero.md) on 2026-12-03: Pro is
  sold as early access from the next beta, while the beta stays private, and Team from 1.0.
  - Point 9's check 13 also refuses a license with `updates_from` beside `update_windows`, and one whose
    `updates_from` isn't `X.Y.Z`. The mapping sets `updatesFrom` when the merged windows are none and every granting
    license without windows waits on the same release.
  - Point 19's first line reads: Pro is sold as early access while the beta is private, and Team from 1.0.
  - Point 19's last line reads: before building the official app, `release.sh` checks that the service's prices list
    a Pro license, every Pro code for each Pro license and every code for each Team license, and before 1.0.0 an
    `updates_from` from 1.0.0 on for each Pro license.
- On 2026-12-06, [ADR-0239](0239-macs-report-to-their-team.md) rewrote in place points 2, 11, 14, 16 and 18 and the
  consequence on what sends nothing: `AccountContext` carries the team's reporter, the daily round ends with the
  team's request, standing or report, `teamReport` is a read-only request, `osmates account report` prints the
  report, and a Mac its team approved sends the team a daily report.
