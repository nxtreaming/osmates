# ADR-0095: Companies pay per user for the official builds, and a license file shows it without locking anything

- Status: superseded by
  [ADR-0141](0141-the-license-file-is-withdrawn-and-osmates-says-nothing-about-payment-until-paid-editions-are-decided.md),
  which keeps point 7's Settings window that keeps the tab it shows. Roadmap RL-03. Amends:
  - [ADR-0006](0006-project-structure-and-tooling.md): `OSMates/Info.plist` also holds the license file's exported
    type and the app's document type, which no `INFOPLIST_KEY_*` setting carries, and `make release` checks that only
    the app and `osmates` carry `OSMatesLicensing` and that no Release binary carries the test key;
  - the rule in `docs/architecture.md` that the app, the CLI and the MCP tools have no use cases of their own:
    `Licensing` is the one use case the app and the CLI run themselves, since no license reaches `osmatesd`.
  [ADR-0106](0106-the-first-run-registers-osmatesd-and-makes-a-first-machine-in-one-click.md) adds to point 7: the
  welcome links the terms of service, the same for everyone and saying nothing about a license, and the License pane
  says that OSMates sends nothing about a license.
  Point 8 is amended by
  [ADR-0122](0122-a-file-opened-with-osmates-or-dropped-on-its-library-opens-the-creator-of-its-kind.md):
  a license file dropped on the library is installed as one opened from Finder.
  Point 9 is amended by [ADR-0130](0130-the-api-is-versioned-with-osmates-and-its-json-schemas-are-published.md):
  `license --json` leaves out a missing license and problem, as no output holds `null`.
- Date: 2026-10-28
- Evidence: `LicenseTests`, `LicensingTests`, `SignedLicenseVerifierTests` (the issuer's golden files and RFC 8037
  A.4), `IssuerKeysTests`, `PreferencesLicenseStoreTests`, `LicenseFileReaderTests`, `LicenseModelTests`,
  `GuideTests`; `make release`'s `verify_app` and `check_license_reach` on an unsigned Release build. Still to run:
  `IntegrationTests.License`, and an ended license on a Linux library machine and a clone of the Windows base, which
  start, run, snapshot and answer MCP tools as without one (group run); `LicenseUITests` and the hand checks (owner);
  the Worker's tests, a run against Paddle's sandbox and a purchase, a seat change and a renewal through the deployed
  Worker to the owner's inbox (osmates.com repository and owner).

## Context

The source of OSMates and its official builds are under the MIT License
([ADR-0087](0087-open-source-notices-and-sbom.md) point 8). The owner decided who pays: companies, government and
self-employed people who use OSMates for paid work pay per user, per year, for the official builds service: the
signed and notarized builds and their updates from osmates.com, an invoice, and a license file. Personal,
non-commercial use, non-profits and public or non-profit schools are free. Each Mac that runs OSMates unattended for
a company counts as one user, and a company may use it for 30 days before buying. Refunds are full for 30 days.
Nothing in the app is ever locked, nothing reminds, badges or counts down, nobody needs an account, and OSMates
emails only the license file, at a purchase, a renewal and a change of seats, with a one-step way to stop renewing.
Paddle sells as the Merchant of Record. The owner deploys osmates.com by hand, and its terms, refund and privacy
pages are already up from RL-04.

Paddle Billing has no license keys. It signs each webhook with HMAC-SHA256 over the timestamp, a colon and the raw
body, may send several `h1` while a secret rotates, wants a 200 within five seconds and before any processing, and
retries 3 times in about two minutes in sandbox and up to 60 times over about two days live, in any order and more
than once. A renewal moves the subscription's billing period before the renewal's transaction is paid, and an issued
invoice creates its subscription before anyone pays it; Paddle doesn't chase an overdue invoice. Its API lists a
subscription's transactions by status and origin with the period each one pays for, and its refunds by action and
status; cancels at the period's end or at once; and removes a scheduled cancellation when `scheduled_change` is set
to null. Its customer portal links carry a token that is temporary and must not be stored. Paddle sends its own
receipts, subscription and payment emails, and turns on checkout recovery emails for new accounts. Its domain review
wants a pricing page with what is delivered, and terms, refund and privacy pages reachable from navigation, with the
seller's legal name; its seller handbook wants three sentences naming Paddle as reseller and Merchant of Record in
the terms, the terms and refund policy accepted before a purchase, and the license emailed at once. A live checkout
must open from an approved domain with Paddle.js, loaded from `cdn.paddle.com`; a hosted checkout needs further
approval. Sandbox needs no approval and takes test cards.

RFC 9864 names the JOSE algorithm `Ed25519` and deprecates `EdDSA`; RFC 8037 gives the key format and test vectors
and says Ed25519 signing is deterministic; RFC 7519 refuses a token on or after its `exp`; RFC 8725 asks for an
explicit `typ` and one algorithm per key. CryptoKit verifies Ed25519, with signatures of its own that are randomized;
the Web Crypto of Cloudflare Workers signs it.

Managed preferences (`com.apple.ManagedClient.preferences`) force keys of an app's preference domain from any device
management service or a profile installed by hand, and `objectIsForced(forKey:inDomain:)` tells them apart. The
app's domain is `com.osmates.OSMates`; the CLI's bundle identifier is another, and workers already read the app's
domain by suite name. SwiftUI routes a URL to an open scene that allows it, comparing the URL's `absoluteString` by
containment.

The osmates.com repository has one Worker for `/api/*` with D1, a rate limiter and Cloudflare Email Sending behind a
`MailSender` port, on Workers Paid, no cron, and a Content Security Policy and opener policy that load nothing from
other origins.

## Decision

1. **What a license is.** A proof that a company paid for the official builds service for a number of people until
   a date. It grants nothing the MIT License doesn't, and nothing in OSMates depends on it.
2. **Who reads it.** `OSMatesLicensing` (Application, Domain, CryptoKit, Foundation) links into the app and the CLI
   only; in the CLI only `osmates license` composes it, and `OSMatesMCP` cannot import it. `osmatesd`, the workers,
   the guest agent and the MCP server never read a license. `make release` stops when `osmatesd` or the worker
   carries the module's name while `osmates` does, and when any Release binary carries the test key.
3. **The file.** `<name>.osmateslicense`, a JWS in compact serialization and an optional newline, at most 16 KiB.
   A reader ignores whitespace around the JWS, which a profile's value pasted from the file keeps.
   - The protected header is exactly `{"alg":"Ed25519","kid":<key>,"typ":"osmates-license+jwt"}`.
   - The claims are `iss` (`https://osmates.com`), `sub` (the license's UUID, lowercase), `iat`, `exp`, `licensee` (1
     to 200 Unicode scalars, no control, format, line or paragraph separator characters: Cc, Cf, Zl, Zp), `seats` (1
     or more) and `period_end`, the end of the paid period, no later than `exp`; dates are whole seconds. Other
     claims are ignored.
   - Base64url without padding. Any other algorithm, type, header member, issuer, key or encoding is refused.
   - Two golden files the issuer signs with RFC 8037's A.1 key pin the format across the two repositories: the
     issuer's tests produce them byte for byte, and `SignedLicenseVerifierTests` reads them.
4. **Keys.** The app trusts the issuer's public keys it ships, by `kid`: `osmates-1`, which signs, and `osmates-2`, a
   standby. Debug builds also trust RFC 8037's A.2 key as `test`. `scripts/make-license-key.swift` makes a key with
   CryptoKit, keeps the private JWK in the login keychain and prints the public key and a key-check file signed by
   it, which the tests verify; the owner keeps a copy of both private keys in his password manager. A new key ships
   before it signs. A key that leaks stops signing and the standby takes over without a release; the leaked key stays
   trusted until the last file it signed has expired, since nothing is gated.
5. **Grace.** The issuer sets `exp` 30 days after `period_end`, so a renewal has a month to reach a Mac that is
   offline or managed, and a failed payment a month to be retried. A license is paid before `period_end`, in grace
   until `exp`, and ended from `exp` on. Dates show as dates, never as a count of days.
6. **Where it lives.** The key `License` of the domain `com.osmates.OSMates`: the app reads its standard defaults,
   the CLI the suite of that name. A forced value, from a `ManagedPreferences` profile, wins, shows "Set by your
   organization" and cannot be removed or replaced from the app or the CLI. An install verifies first, keeps the
   current file when the new one fails, keeps a newer file of the same license over an older one, and replaces a
   different license.
7. **Settings > License.** A tab beside General, Agents and Updates, and the Settings window keeps the tab it shows:
   who is free and who pays, with a link to osmates.com/pricing; the file's licensee, people, paid-through and
   valid-until dates, or the date it ended; Add License File…, a drop on the pane and Remove License, which asks
   first. Nowhere else: no window, sheet, alert, notification, badge, Dock or menu bar item, and no difference
   anywhere else in the app.
8. **Opening a file.** The app exports the type `com.osmates.license` (extension `osmateslicense`, conforming to
   `public.data` and `public.content`) and owns it as a viewer. The library window's scene takes these files beside
   the app's links; its view installs the file and opens Settings at the License tab, which shows the result.
9. **The CLI.** `osmates license` shows the file and its standing, with `--json`; `osmates license install <file>`
   and `osmates license remove` change it. None needs `osmatesd`.
10. **No network.** The app and the CLI never send anything about a license. A renewed or changed file arrives by
    email and is opened like the first.
11. **The issuer.** The osmates.com Worker, in that repository, issues files.
    - Its webhook checks Paddle's signature over the raw body against every `h1` within 5 seconds, queues the
      subscription named by `subscription.created`, `subscription.updated`, `transaction.completed` or
      `adjustment.*` in D1, and answers. The work runs after the answer, and a cron every 10 minutes runs what failed.
    - A job reads the subscription, the customer, the business, the subscription's paid transactions and its approved
      refunds back from Paddle's API, so order and repeats don't matter.
    - A file is issued only for a period Paddle collected: a paid checkout, invoice or renewal transaction covers the
      subscription's current billing period. First seen, that is a new license with the price's quantity as seats
      and the checkout's licensee, else the business's name, the customer's name or the email. A later period end is
      a renewal; another quantity is a change of seats.
    - A renewal not yet paid, an unpaid invoice, a payment past due, a cancellation or a pause is recorded, and no
      file is issued.
    - An approved full refund of the transaction that paid the current period cancels the subscription at once. A
      refund of a seat change or an older period cancels nothing.
12. **Email.** Each new file is mailed once, as an attachment, from `beta@osmates.com`: a purchase, a renewal, a
    change of seats. The send claims the file in D1 first and gives the claim back when it fails, and the job's next
    run sends it. An address the sender reports undeliverable is final and marked for the owner to resend by hand.
    Nothing else is mailed by OSMates. Paddle's own emails are Paddle's, as Merchant of Record; checkout recovery is
    off.
13. **Stopping renewal.** Each license email carries a link with a new random token, whose SHA-256 D1 keeps while it
    keeps the license. The link opens a page with one button: Turn off renewal, which cancels at the period's end
    (at once while a payment is past due, which the page says), or Turn renewal back on, which removes the scheduled
    cancellation. The page shows the state Paddle returns as soon as the button is pressed. Opening the link changes
    nothing.
14. **Checkout.** `osmates.com/pricing` says first who is free, then who pays and the price, what a company gets, and
    takes the number of people and the name on the license; buying accepts the terms and the refund policy, which the
    form links; Paddle.js opens the overlay checkout with the price, the quantity and the licensee. Only `/pricing`
    loads Paddle.js, under a Content Security Policy of its own and an opener policy that allows popups, for payment
    methods that open one. It is also the default payment link, and says how to install the file. Changes of seats
    are made by request in Paddle's dashboard, with proration, and an invoice with payment terms is a Paddle invoice;
    both reach the same webhook.
15. **Pages.** `/terms`, `/refund` and `/privacy` gain the price's link, renewal and how to stop it, that a refund
    ends the subscription, and what buying shares with Paddle and keeps in D1, kept one year after a subscription
    ends. Every page's footer links Pricing beside the three. Buyer support is by email and through Paddle; no phone
    number is published.
16. **Sandbox first.** Until the owner's live Paddle account is approved, the site runs on Paddle's sandbox, signs
    with the RFC 8037 test key, which only Debug builds trust, mails only osmates.com addresses, and its terms still
    say nobody owes anything. Going live changes the site's checkout constants and those lines, the Worker's
    variables and its secrets together, and the deploy guard refuses a mix.

## Not chosen

- Terms on the build and a sheet to accept them: the builds are MIT and the service terms are accepted at checkout.
- Telling official builds by their code signature: no terms bind a build, so nothing differs.
- Refreshing the file from the app, or any call home: a request that names the license every day, for a file the
  renewal email already brings, and a privacy note to explain it.
- Issuing a file at the subscription's update: Paddle moves the period before it collects the renewal.
- Doing the work inside the webhook's request: Paddle wants an answer within five seconds.
- Paddle's customer portal links in the email: their token is temporary, and the portal's cancellation can add a
  survey and an offer to stay.
- A cancel link signed with a secret: a secret to keep and rotate, where stored hashes need none.
- Paddle's hosted checkout: live use needs further approval.
- Keys of a payment provider, activation or counting of Macs: tracking and a gate, which the owner ruled out.
- PASETO, COSE or CWT, or JSON with a signature of our own: not IETF JOSE, binary, or a format nobody else checks.
- A download on the success page, a lookup by invoice number, a resend form: the email is the delivery, and a lost
  one is resent by hand from D1.
- A page to change seats yourself: by request is enough while few companies buy; it can come later.
- Revoking files on Macs after a refund: nothing reads a license, so the file only says what it said.

## Consequences

- An ended or refunded file keeps saying what it said until its `exp`, and a file nobody renews ends quietly in
  Settings. That is the cost of no network and no gate.
- A renewal's file arrives after Paddle collects it, which can be days after the period starts when a card fails; the
  month of grace covers that.
- A job that fails waits for the cron, so a file can arrive up to 10 minutes late, and longer while Paddle's API or
  Cloudflare's email fails.
- Paddle's legally required renewal notices, payment failures and confirmations still reach buyers; OSMates sends
  nothing beside the license emails.
- Forwarding the license email forwards its renewal link. The email says to pass on the file, Paddle confirms a
  cancellation by email, and the page turns renewal back on.
- A company with many Macs redeploys the yearly file, by profile or by hand; the month of grace covers that.
- A file the issuer signs in sandbox opens only in a Debug build; a Release build says it is signed by an unknown key.
- Going live is one commit with Paddle's live IDs and the end of the test-mode lines, the owner's secrets and a
  deploy. A key rotation is a release before the Worker's secret changes, unless the standby takes over.
- `/pricing` is the one page that loads a script from another company, and the privacy page says so.
