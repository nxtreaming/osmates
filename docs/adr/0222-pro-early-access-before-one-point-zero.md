---
status: accepted
date: 2026-12-03
---

# ADR-0222: Pro is sold before 1.0 as early access, whose year of updates starts on 1.0's release day

## Context

- [ADR-0212](0212-account-sign-in-and-entitlements.md) point 19 says nothing is sold while the beta is private. On
  2026-12-03 the beta stays private and Pro goes on sale with the next beta: anyone may buy it, and buying gives the
  download without an invite. Free testers keep the invite and the gated beta page
  ([ADR-0216](0216-one-public-appcast-for-both-channels.md) point 7), and their Macs run Free.
- Pro's year of updates starts at purchase ([ADR-0164](0164-free-pro-and-team-editions.md) point 10). Bought during the
  beta, it would be spent on betas and could run out before 1.0.
- Early access costs 49 USD once, what Pro and its renewal cost. Pro keeps that price at 1.0 unless a later decision
  changes it, and never costs less than early access. Team isn't sold until 1.0, since its subscription would bill
  during the beta. A refund stays possible for 14 days, and buyers are
  told that a beta may need their machines made again before 1.0.
- The account service grants a license from its product's metadata, never from a discount. A license's year is the
  list of `update_windows` in its entitlement, and a license without one covers every release. 0.1.0 reads the
  entitlement with `Decodable`, which ignores a claim it doesn't know.
- ADR-0212 point 19 has `release.sh` check, before the first release that sells, that the service's prices list every
  feature code. That release is the next beta, and the check isn't built yet.

## Decision

1. **The product.** Early access is a product of its own in the account service's catalog, "OSMates Pro (early
   access)": one-time, 49 USD, plan `starter`, cycle `lifetime`, kind `license`, Pro's feature codes, and
   `updates_from` `1.0.0` in its metadata. While it sells, Pro, its renewal and Team are archived, so the prices list
   one OSMates plan. At 1.0 it is archived and the other three come back, Pro at early access's price. Each product is sold once per person, so a
   holder who tries Pro after 1.0 is offered the renewal.
2. **The year waits for 1.0.** A license bought from it holds a year of updates with no dates, waiting for 1.0.0. Once
   1.0.0 is out, the service records its `OSMatesReleaseDate` and dates every waiting year from that day for 12
   months. Until then the license has no `update_windows` and its claim carries `updates_from` `"1.0.0"`; the two never
   appear together. Every release before 1.0 is dated before it, so no windows is exactly `[0, 1.0 + 12 months]` until
   then. A renewal is refused while the year waits, as nothing is due.
3. **The entitlement.** Check 13 also refuses a license with `updates_from` beside `update_windows`, and one whose
   `updates_from` isn't `X.Y.Z` as Semantic Versioning's core writes it. The private package's mapping sets
   `Entitlement.updatesFrom` when the merged windows are none and every granting license without windows waits on the
   same release. A Team seat or a manual grant covers every release for good, so beside one no release is named.
   `updatesFrom` is optional and additive in the JSON, osmatesd's XPC value and the command line's schemas, and
   `updatesFromName` gives the release as people name it, 1.0 for 1.0.0.
4. **Settings > Account.** While `updatesFrom` is set and there are no windows, the coverage section shows "Pro
   updates", "A year from OSMates 1.0", and the line "Your year of updates starts on the day OSMates 1.0 comes out.
   Until then, every beta runs as Pro." The edition stays OSMates Pro, with no badge or countdown (ADR-0164 point 18).
   Once windows come, "Pro updates through" takes over.
5. **The command line.** `osmates account` prints "Pro updates: a year from OSMates 1.0" where Pro with windows prints
   "Pro on releases through", and `--json` carries `updatesFrom`.
6. **Updates.** Nothing changes in Sparkle. Without windows it offers every release on both channels, and before 1.0
   every release is a beta. From 1.0 the windows are `[0, 1.0 + 12 months]`, and a later release is held back with
   Install Anyway… as for any Pro (ADR-0164 point 19).
7. **The release check.** Before building the official app, `release.sh` reads `https://api.osmates.com/v2/pricing`
   and stops unless it lists a `starter` license, each `starter` license lists every Pro code of
   `docs/reference/edition-features.json`, and each `team` license, while Team is for sale, lists every code. Before
   1.0.0 each `starter` license must also name a release from 1.0.0 on in `updates_from`. It doesn't read `on_sale`:
   the release comes before selling opens.
8. **The download.** A buyer downloads from the TablePro Account, which links the newest build of the public appcast
   for an account that holds a live OSMates license. The app has no part in it.
9. **The switches.** The account service's checkout switch and osmates.com's selling switch stay off until the next
   beta's release day, so everything above ships before anything is sold.
10. **The agreement.** `docs/legal/eula.md` says that Pro bought before 1.0 starts its year on 1.0's release day and
    keeps Pro on every release before it, and its Beta versions section says that a beta may have bugs, change or
    remove features, and change how machines are stored, so that a machine may have to be made again, which the
    release notes say.

## Consequences

- Buying Pro during the beta costs no updates: every beta runs as Pro, then the year runs from 1.0.
- At 1.0 the release date is recorded in the account service right after the release job publishes it. Between the
  two, early-access Macs still cover every release, which gives them nothing extra.
- An activation file made before 1.0 carries no windows and lasts at most 366 days, so it ends within a day of when the
  true window would.
- 0.1.0 ignores `updates_from` and runs an early-access license as Pro.
- `release.sh` needs the account service to answer before it builds the official app.
- The pricing page, the terms of sale and the guide say early access while it sells, and go back to Pro at 1.0.

## Alternatives

- A discount on Pro: a discount carries no metadata the service grants from, it would have to be applied to every
  checkout and ended at 1.0, and the license would read as Pro at full price, with its year from purchase.
- A second price on Pro: the catalog keeps one price per currency on a product.
- Adding the months from purchase to 1.0 to the year: the length would depend on when 1.0 comes, and the windows would
  still need 1.0's date.
- A guessed date for 1.0 in the claim: wrong as soon as the date moves.
- Team during the beta: its subscription would bill for a beta.
- A countdown to 1.0 or a badge in Settings: ADR-0164 point 18 rules them out.

## Amendments

- The consequence on recording 1.0's date is rewritten in place by
  [ADR-0230](0230-releases-built-and-hosted-on-github.md) on 2026-12-05: the release job publishes releases.
- The context's line on the price, point 1 and the first alternative are rewritten in place by
  [ADR-0238](0238-free-for-every-use.md) on 2026-12-06: Pro keeps early access's price at 1.0.
