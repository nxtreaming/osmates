---
status: accepted
date: 2026-11-10
---

# ADR-0164: OSMates comes as Free, Pro and Team, and osmatesd decides each Mac's edition through one port

## Context

[ADR-0141](0141-license-files-and-payment-messages-removed.md) withdrew the license file and kept OSMates silent about
payment until paid editions were decided. They were decided on 2026-11-01 and 2026-11-03, and settled on 2026-11-09:

- Work use needs Pro or Team. Free covers personal use, learning and teaching, unpaid open-source work, non-profit
  organizations, and public or non-profit schools. Free runs at most two machines at once, needs no account and sends
  nothing.
- Pro is bought once per person, for three Macs, with a year of updates. After the year, Pro stays on every release
  dated within it. Team is Pro for each named seat, sold by the seat and the year.
- Pro adds unattended runs (Start at Login and the start after a power failure, keeping the Mac awake, an update
  finished without the app, the watchdog's restart of a hung machine), recording export, proxy credentials, the agent
  sandbox, and later a CI runner, a test matrix and making and pushing templates and images. The egress allowlist is
  Free. 3D acceleration for Linux and the Omarchy and Debian desktop templates are Free.
- There is no trial: Free is the trial, and a refund is possible for 14 days. A refused action offers See Plans and
  Account Settings and nothing else. No badge, countdown, reminder or nag.
- A lapsed licence (a seat removed, a subscription ended, a refund, a Mac offline past its entitlement) stops nothing
  that runs. New starts past two, Pro features turned on and exports are refused. Protections already set keep
  working, and the settings stay, so a renewal restores everything.
- The beta is free for everyone, and nothing is sold during it.
- The gates and today's features stay MIT in this repository. The account client and the Pro features not built yet
  go in a private package that only the official build carries. A trademark policy lets a rebuilt app be shared, not
  under the OSMates name or icon.
- Accounts, licences and payment live in an account service at `account.osmates.com` that is not built for OSMates
  yet. This repository has no network, account or payment code for it.

Some facts shape the seam:

- Every Pro feature built so far, and the machine count, are MIT code in osmatesd, the app and the worker, which Free
  uses too.
- [ADR-0092](0092-publishing-docs-with-each-release.md) point 8 defines a beta: a build before 1.0.0, or one released
  on Sparkle's beta channel.
- A SwiftPM manifest can look for a folder inside its package and declare a dependency only when it is there. Xcode's
  manifest sandbox reads only inside the package's folder. Xcode keeps a manifest it has read in the shared SwiftPM
  cache, keyed by the manifest's text, and keeps the package graph it resolved in its derived data, so a folder that
  appears or goes is not seen until both are fresh. `swift package purge-cache` clears the cache.

## Decision

1. **Editions.** `Edition` is `free`, `pro` or `team`, as words name it. The app never asks who uses it. Prices,
   checkout and the terms of sale live on osmates.com and its account site, never in this repository; the official
   app's license agreement is here (point 17).
2. **What Pro adds.** `EditionFeature`, in `OSMatesDomain`: `moreMachines`, `startAtLogin`, `keepMacAwake`,
   `unattendedUpdate`, `watchdog`, `recordingExport`, `proxyCredentials` and `agentSandbox`. Team includes them all.
   Everything else is in every edition: the three systems, creation, imports and disk export, snapshots, clones,
   `osmates run` (counted in the two), files, shares, clipboard, discs, networks and the egress allowlist, ssh, the
   command line, MCP and every tool and profile, permissions, approvals, the lease, Take Control, Undo Agent Session,
   the audit trail, viewing recordings, Remote's direct paths, Time Machine backups, OSMates' own templates and 3D
   acceleration. A Pro feature built later gets its case when it lands, its code in the private package behind a port
   here.
3. **One port, and osmatesd decides.** `EditionSource` (`OSMatesApplication/Ports`) answers `entitlement()`. osmatesd
   composes one source and wraps it in `Editions`, which reads it at each check, so a lapse needs no timer and a
   renewal shows at the next check. A source never waits on the network. `DaemonRequest.edition`, read-only and
   allowed to the app, the person and an agent's session, answers `DaemonReply.edition(Entitlement)`;
   `XPCVirtualMachineService` implements the port over it for the app, the command line and MCP. The trail does not
   record it: it names no machine and changes nothing. `FakeEditionSource` in `OSMatesTesting` stands in for tests.
4. **Free.** `FreeEdition` is the source of every build from source: Free, basis `builtFromSource`, no account,
   nothing sent.
5. **The beta.** `EditionSources.choose` gives a build that ADR-0092 calls a beta `BetaEdition`, before any other
   source: every feature, no limit, no account and no end, basis `beta`. The official app's account is asked only
   outside a beta. `ReleaseStage` moves to `OSMatesDomain` so that the rule and the About panel read one definition.
   osmatesd reads the version, `OSMatesReleaseChannel` and `OSMatesReleaseDate` from the app it runs from
   (`EditionBuild.installed(at:version:)`).
6. **The private package.** The official app's private package is a SwiftPM package at
   `Packages/OSMatesEdition/Pro`, a submodule of a private repository, with the product and module `OSMatesPro`,
   depending on `../../OSMatesKit`. It exports `OSMatesPro.account(_:)`, as amended on 2026-11-26.
   `Packages/OSMatesEdition` is a second local package of the project, which only osmatesd links: its manifest adds
   `Pro` and the condition `OSMATES_OFFICIAL_EDITION` when `Pro/Package.swift` is there, and its one file,
   `OfficialEdition`, returns the private source under that condition and nil otherwise. A checkout without the
   private package builds a complete app, Free outside a beta; one with it builds the official app.
   - The Makefile keeps a checkout with `Pro` in `.build/xcode-official` and one without in `.build/xcode`, as Xcode
     keeps a package graph per derived data folder.
   - `make edition` refuses without `Pro`, builds, and checks that osmatesd carries `OSMatesPro` (its mangled names
     start `10OSMatesPro`). When Xcode built from a manifest it had read without `Pro`, it says to run
     `swift package purge-cache` and build again.
   - A build from source can lift the limit and turn on today's Pro features: the MIT License allows it, and the
     official app's terms bind the official app only.
7. **Releases.** `make release` of the default channel builds the official app: `release.sh` stops before building
   unless `Pro` is a submodule HEAD records, checked out at that commit with no changes, and `verify_app` stops unless
   osmatesd carries `OSMatesPro`, no other program does, and osmatesd does not read `TestEdition`. A beta needs no
   private package. Each release writes its commit's date in UTC, such as `2026-11-10T08:30:00Z`, to the app's
   `OSMatesReleaseDate` from `OSMATES_RELEASE_DATE`, which `Configs/Shared.xcconfig` leaves empty, and checks it.
8. **The value.** `Entitlement` holds `edition`, `basis` (`builtFromSource`, `beta` or `account`), `features` sorted,
   `updatesThrough`, `validThrough`, `lapse` and `renewalPrice`, what renewing the year of updates costs as the account
   says (`amount` and an ISO 4217 `currency`), which only the account client sets. Gates read `features`.
   `machineLimit` is 2 without `moreMachines`. `admitsStart(whileHolding:)` judges a new start only: a machine that
   runs keeps its place. A Debug osmatesd whose default `TestEdition`, in its own domain `com.osmates.OSMates.Daemon`,
   names a JSON file at its launch takes that file as its source and reads the `Entitlement` in it at each check, so
   tests run Free, Pro or a lapse without an account; Release builds do not read it.
9. **A lapse.** `Editions` gives Free with an `EditionLapse` once `validThrough` has passed (`unconfirmed`), or the
   build is past the year of updates (`releaseAfterUpdates`), and the account client gives `ended` itself. A source
   that fails gives Free with `unreadable` and a line in osmatesd's log. A gate asks
   `allows(_:_:)` with a `FeatureUse`: `add` (turning on, a new use, an export) needs the feature; `remove` never
   does; `keep` (what is set, applied again at a start, a login or a restart) needs it unless the feature is a
   protection (`keepsWhatIsSet`: proxy credentials), which keeps working once set. Keep-awake, Start at Login and the
   watchdog stop at their next use, with their settings kept. The account's word lasts 14 days and is refreshed daily
   by the account client; the public code only reads `validThrough`.
10. **The year of updates.** `covers(released:)`: a release dated on or before `updatesThrough` keeps Pro for good.
    A build without a release date, a Debug build or one from source, is covered. Team and the beta have no year.
11. **One line for every start.** Every machine holds one of the edition's places from its worker's launch until it
    reports stopped, failed or suspended, as point 7 of [ADR-0104](0104-shared-errors-and-recovery-actions.md)
    counts a macOS machine's. Every start goes through osmatesd's line: the app's, the command line's and MCP's,
    Start at Login, `osmates run`, clones and sandboxes, the start job `osmates code` sends, a spec file's machine, a
    revert that boots from memory and a creation's installation or set-up boot.
    - While `machineLimit` is set, a start past it is refused once its own refusals pass and before anything is saved
      or launched, or waits, as point 8 of ADR-0104 says who waits. A macOS start past the framework's two hears of
      that limit first, since Pro would not lift it.
    - The line hands on the first entry every limit it needs has room for, and reads the edition again each time, so
      a stop, a renewal or a change to Pro hands it on. A refusal of the framework holds back macOS entries only.
    - A restart, a revert of a running machine and a start from the disk after memory that did not load keep the
      run's place. An update's bring-back takes back the places the update took away.
    - Nothing that runs stops, pauses or suspends.
12. **The gates.** Each asks `allows(_:_:)` where its feature runs:
    - turning keep-awake, Start at Login or the watchdog on is `add`, turning it off `remove`;
    - a start applies keep-awake only with the feature (`keep`); without it the Mac may sleep, the start says so,
      and the setting stays; a run that kept the Mac awake keeps it until it stops;
    - Start at Login's round (`keep`) starts nothing without the feature and records `notStartedAtLogin` with the
      refusal for each machine, which no notice tells;
    - the watchdog's restart and stop (`keep`) are refused before the stop, so the hang notice comes as for a
      machine without a watchdog;
    - `OSMates --finish-update` sends its drain as unattended, and osmatesd refuses it before anything drains
      (`add`); the sheet's finish drains in every edition;
    - an export (`add`): `recordings export`, `recordings show --json` and Export…, which the clients ask osmatesd
      about first, since they build the export themselves;
    - adding, changing and granting a credential and installing its authority (`add`); grants set keep serving
      (`keep`), and revoking, ending and removing are `remove`;
    - making an agent sandbox (`add`).
13. **Refusals.** `editionRequired(feature, entitlement)` is `failed`, exit status 1, and
    `editionMachineLimit(machine:running:entitlement:canWait:)` is `temporary`, 75, as the command line's kinds
    already have it. The words say what needs Pro and why the Mac runs Free (`Entitlement.standing`). The actions are
    Wait to Start for the limit, then See Plans (`openPage(.plans)`) and Account Settings (`accountSettings`) only,
    the account first on a Mac whose Pro or Team lapsed, within ADR-0104's two actions, so Wait to Start leaves room
    for the first of them. No trial, price, badge or notice.
14. **`osmates account`.** It prints what osmatesd decided: the edition and why, the machines at once, the Pro
    features, the year of updates, how long the account's word holds, and how a build gets an account. `--json`
    prints the `Entitlement`. It signs nothing in.
15. **MCP.** A session reads the edition once, when its client first asks for the instructions, and on a Mac whose
    edition limits its machines adds one sentence. tools/list is the same in every edition.
16. **What is not here.** No network, account or payment code, no trial, no key. The account client, its sign-in
    by email code, passkeys and GitHub, the printed device code and the offline file come in the private package.
17. **Licenses.** The source stays MIT, and a build from it is its builder's under MIT.
    - `docs/legal/eula.md`, the OSMates License Agreement, covers the official app as a whole and its private part:
      who uses which edition, the year of updates, what may not be done (selling the private part, taking it out,
      working around the edition's checks) and no warranty. osmates.com publishes it at `/terms` with the terms of
      sale, which the welcome and Settings > Account link. Nothing is accepted in the app.
    - A build that carries the private package declares the app `MIT AND LicenseRef-OSMates-License-Agreement` in its
      SPDX document, with the agreement's text, and so does its release's disk image; the guest agents stay MIT. The
      build phase passes the agreement when `Pro/Package.swift` is there, the license policy leaves the app's own
      license to OSMates, and `verify_app` stops unless the document declares the agreement exactly when osmatesd
      carries `OSMatesPro`.
    - The trademark policy, `TRADEMARKS.md` at the repository root, keeps the name and icon for the official app: a
      rebuilt app may be shared under another name and icon.
    - WinFsp's exception for free and open source software doesn't cover a program distributed with proprietary
      software, so the official app hands on WinFsp's unmodified installer under plain GPLv3 (`GPL-3.0-only`) as an
      aggregate, with the source of its release beside each disk image, as before. The license policy allows
      `GPL-3.0-only` only for a component carried unlinked, and every GPL component names its `sourceArchive`.
    - viofs' `virtiofs.exe` runs on WinFsp's DLL, so its exact source goes beside each release too: virtio-win's
      manifest names the commit of `kvm-guest-drivers-windows` that built it, and `make release` of the default
      channel stops until it does. A beta has no proprietary part yet, so it needs none.
18. **Settings > Account.** A pane after General shows the edition, why the Mac runs it (`basis` and `lapse` in the
    app's words), the year of updates and how long the account's word holds, the machines at once, and what Pro adds,
    each Included or Not included, with See Plans and the license agreement. `AccountModel` reads `EditionSource` at
    each view's appearance. A control a gate would refuse (`allows(feature, .add)` false) is disabled while off,
    with the footer "Requires OSMates Pro." and the refusal's actions; one that is on stays enabled, and an edition not
    read yet disables nothing, as osmatesd still decides. Export… of a recording is disabled the same way. Account
    Settings… of any refusal opens this pane, in the library and from a machine's window, whose worker opens the app
    link `osmates://account`; both offer See Plans too. The pane signs nothing in until the private package adds it.
19. **Updates past the year.** Sparkle offers a Pro Mac the newest release its year covers, compared with the
    appcast item's date, which `appcast.sh` sets to the release commit's date that `OSMatesReleaseDate` carries and
    checks. A release past the year is offered only after Install Anyway… in Settings > Updates, which says it
    exists, what renewing the updates costs when the account gives `renewalPrice`, that renewing takes it with Pro,
    and that installed without renewing it runs as Free. A beta, Team, Free and a build from source have no year.
    - No check runs until osmatesd has told the edition, and a lapse that can't tell its year keeps the last one the
      app read, so an update never quietly turns a Pro Mac into Free.
    - The app reads the edition at launch and again once osmatesd is registered. A check of Sparkle's own that finds
      none reads it again and runs once it is read; a check the person asks for reads it first, and Sparkle shows
      them why when the read can't tell the year.

## Consequences

- osmatesd decides the edition before anything asks, and the app, the command line, MCP and osmates-remoted's sessions
  read the same value. Gates, machine places, Settings > Account, the legal texts and the updates' filter build on this
  port.
- Every build before 1.0.0 is a beta, Debug builds included, so it runs everything; tests of Free and of a lapse set
  `TestEdition`. At 1.0.0 the default channel's builds ask the account. Whether a beta-channel build after 1.0.0 keeps
  the beta's entitlement is decided before 1.0.0.
- A stable release cannot be made until the private repository exists and is a submodule here.
- A checkout that gains or loses `Pro` builds in another derived data folder, and may need
  `swift package purge-cache` once; `make edition` and `make release` say so instead of shipping the wrong edition.
- ADR-0141's silence ends: the app, the command line, MCP and the guide may say what each edition holds and who needs
  which, as the later parts add them.
- A Free Mac's third machine waits or is refused with why; an agent's start waits by default. Pro features already set
  keep their settings through a lapse, and a renewal turns them on at their next use.
- A refusal shown in the app offers Account Settings…, which opens Settings > Account.
- A release of the default channel needs viofs' source commit in `ThirdParty/virtio-win/component.json` first.
- osmates.com's `/terms` and `/pricing` carry the license agreement, the terms of sale and the plans; the site
  deploys them.

## Alternatives

- Waiting for the account service before any app work: the public beta would wait for both.
- Moving today's Pro features into the private package before the repository is public: the machine count can't
  leave osmatesd, and the features have stock stand-ins anyway.
- A prebuilt binary of the private package: a binary pipeline for no gain.
- A manifest keyed on an environment variable: Xcode neither passes nor keys it.
- Package traits: Xcode sets them in the project file, the same for every checkout.
- Turning Xcode's manifest cache off for every build: no documented switch, and every public build would pay for a
  case only the official checkout has.
- A trial: decided against on 2026-11-09.
- Pro for beta testers only, by code: the beta is free for everyone.

## Amendments

- On 2026-11-11, points 5, 6, 7, 10, 17 and 19 and the consequence on a beta after 1.0.0 are amended: only a build
  before 1.0.0 gives everyone the beta's entitlement, on either channel. `EditionSources.choose` reads
  `EditionBuild.isBeforeOnePointZero`, the version alone; `ReleaseStage` keeps the channel for About's "Version x beta",
  and Sparkle's channels still follow `OSMatesReleaseChannel`. From 1.0.0, a build of Sparkle's beta channel follows the
  editions as a release does: the official app's account decides, with its year of updates, and one built from source is
  Free, so point 6's "Free outside a beta" reads "Free from 1.0.0". `make release` takes such a beta for the official
  app, so it needs the private package and viofs' source; a beta before 1.0.0 built with the private package needs
  viofs' source too. `SoftwareUpdater` lets Sparkle check before osmatesd answers only in a build before 1.0.0.
  `docs/legal/eula.md` and `TRADEMARKS.md` name legal@osmates.com as the contact, and the agreement has no governing-law clause.
- On 2026-11-11, the context's line on the beta, points 5, 6, 7, 10, 17, 18 and 19, the first consequence, the
  consequence on viofs' source, the last alternative and the amendment above are amended again: selling starts once the
  account service is ready, during the private beta too, so the official app's account comes before the beta's rule.
  `EditionSources.choose` returns the official source whenever the build carries the private package, on any version
  and either channel; a build without it gets `BetaEdition` before 1.0.0 and `FreeEdition` from 1.0.0, so the basis
  `beta` is a build without the private package before 1.0.0. Beta testers get no plan of their own: a tester's Mac
  runs what its account holds, Free without Pro or Team. Pro and Team are as decided.
  - The context's line on the beta reads: only a build without the private package runs everything before 1.0.0, and
    Pro and Team are sold once the account service is ready. The last alternative's reason reads "testers get no plan
    of their own".
  - The first consequence reads: only a build without the private package runs everything before 1.0.0, Debug builds
    included, and is Free from 1.0.0; a build with it asks the account on every version and channel. In a checkout
    with the private package a Debug osmatesd follows the account too, so tests that need Pro set `TestEdition`, as
    tests of Free and of a lapse do.
  - The consequence on viofs' source reads: every official release, a beta before 1.0.0 with the private package
    included, needs viofs' source commit in `ThirdParty/virtio-win/component.json` first. Point 17's "A beta has no
    proprietary part yet, so it needs none" reads "A beta before 1.0.0 without the private package needs none".
  - `SoftwareUpdater` lets no build check before osmatesd answers, since only osmatesd knows whether it carries the
    account client.
  - `make release` takes any release whose checkout has the private package for the official app, so a beta before
    1.0.0 with it needs the submodule recorded and clean, `osmatesd` carrying `OSMatesPro`, and viofs' source. Only a
    beta before 1.0.0 may leave the package out.
  - Settings > Account links the license agreement only for the basis `account`, as only the private package is
    under it.
  - `Entitlement.standing`, Settings > Account and `osmates account` say that before 1.0 a copy without account
    sign-in runs everything. The guide and the agreement no longer say that every build before 1.0 runs everything or
    that nothing is sold before 1.0.
- On 2026-11-11, point 2's "Remote's direct paths" reads "every remote path": OSMates runs no relay, and the Remote and
  Team + Remote plans are dropped. Every remote path is direct, through the person's own network, VPN or tailnet, and
  in every edition, so `EditionFeature` has no remote case. MCP from cloud clients through the person's own Tailscale
  Funnel, with OAuth on the Mac, comes after 1.0 in its own decision.
- Point 2 is amended by [ADR-0179](0179-macos-template-for-xcode-work.md) on 2026-11-11: making templates lands as
  `templates`, "Making templates", which `template make` and the catalog's macos-xcode need; using a template, and
  OSMates' own agent-linux, stay in every edition.
- Points 2 and 12 are amended by [ADR-0184](0184-ci-jobs-in-throwaway-clones.md) on 2026-11-12: the CI runner lands
  as `ciRunners`, "CI runners". Adding a GitHub runner pool and each GitLab job's prepare are `add`; each fill of a
  pool's slot is `keep`, so a lapse leaves the slots waiting and stops no job under way.
- Point 2 is amended by [ADR-0185](0185-test-matrix-with-junit-reports.md) on 2026-11-12: the test matrix lands as
  `testMatrix`, "Test matrix", an `add` when `osmates matrix` plans.
- Point 2 is amended by [ADR-0186](0186-templates-through-oci-registries.md) on 2026-11-12: pushing a template to an
  OCI registry lands as `templatePush`, "Pushing templates", an `add` at each push; pulling one stays in every edition.
- Point 2 is amended by [ADR-0194](0194-cloud-clients-through-tailscale-funnel.md) on 2026-11-12: MCP from cloud
  clients comes through the person's own Tailscale Funnel as ADR-0194 decides, not after 1.0, and in every edition, as
  every remote path does.
- Points 2 and 9 are amended by [ADR-0195](0195-organization-policy-through-managed-preferences.md) on 2026-11-13: an
  organization's managed preferences land as `managedPolicy`, "Organization policy", a Team feature that Settings >
  Account lists. It is a protection (`keepsWhatIsSet`), and no gate reads it: the organization's keys apply in every
  edition.
- Points 2, 12 and 13 are amended by [ADR-0196](0196-audit-export-for-organizations.md) on 2026-11-13: audit export
  lands as `auditExport`, "Audit export", a Team feature. `audit export` and setting the daily export are `add`, each
  daily run `keep`. `EditionFeature.edition` names the edition that adds a feature, and the refusal of a Team feature
  says it needs OSMates Team, with "OSMates Team adds it." for its suggestion.
- Point 2 is amended by [ADR-0197](0197-organization-images-and-their-signatures.md) on 2026-11-13: the organization's
  images land as `sharedImages`, "Organization images", a Team feature: listing them and setting the person's
  repositories are `add`. The image keys of the organization's profile apply in every edition, and pulling stays in
  every edition.
- Point 2 is amended by [ADR-0203](0203-agent-trajectories-for-training.md) (2026-11-13): Pro adds `trajectories`,
  `osmates trajectory run`, `capture` and `export`.
- Points 3 and 6 are amended by [ADR-0212](0212-account-sign-in-and-entitlements.md) on 2026-11-26: the private
  package exports
  `OSMatesPro.account(_ context: AccountContext) -> any OfficialAccount`, the account that is also the edition's
  source, in place of an edition source for a build, and `OfficialEdition.account(_:)` returns it. osmatesd composes
  the account beside the edition, `UnavailableAccount` in a build without it, and hands waiting starts on when the
  account's word changes. `XPCVirtualMachineService` implements `AccountService` over the account's requests, which
  only the app and the person send; an agent's session reads the edition alone.
- The second amendment of 2026-11-11 is amended by [ADR-0212](0212-account-sign-in-and-entitlements.md) point 19 on
  2026-11-26: nothing is sold while the beta is private. The context's line on the beta reads: only a build without
  the private package runs everything before 1.0.0, and nothing is sold while the beta is private.
- Point 14 is amended on 2026-11-27: `osmates account` reaches the account as Settings > Account does.
  - `account`, its default `show`, prints the account beside the edition; `--json` prints `AccountOverview`, the
    `AccountStatus` and the `Entitlement`.
  - `sign-in` opens `osmates://account/sign-in` in the app at the Mac's screen and waits for the account to report
    signed in. Over SSH, or with `--device`, it prints only the device code's page and code, and Control-C ends
    osmatesd's flow with `cancelSignIn`. Control-C only stops the wait for the app's page, whose flow the app holds.
  - `sign-out [--remove-this-mac]`, `macs`, `remove-mac`, `refresh`, `machine-id` and `import <file>` do what the
    pane does. Removing this Mac while its activation file holds its place is refused before osmatesd hears of it,
    with `accountMacHeldOffline` and the sign-out that keeps the place, as the pane's option is off then.
  - A build without the private package shows that it has no account, and every other subcommand answers
    `accountUnavailable`.
  - Point 16 now reads: the device grant and its polling stay in the private package, and the MIT command line
    prints only the page and code that osmatesd's account returns.
- Point 15 is amended on 2026-11-28: the instructions wait at most 5 seconds for the edition, read together with the
  organization's keys ([ADR-0195](0195-organization-policy-through-managed-preferences.md) point 8). A source that has
  not answered by then adds nothing for the rest of the session, as one that fails does. The answer to a client's first
  request, `server/discover` or `initialize`, waits for the instructions, and an `osmatesd` that launchd could not spawn
  held it for good.
- On 2026-11-28 the decision is accepted, with these amendments by
  [ADR-0212](0212-account-sign-in-and-entitlements.md), which records the account client:
  - The context's last line reads: the account service exists at `account.osmates.com` and `api.osmates.com`. This
    repository carries the account's ports, the browser step and the machine ID, and the private package carries the
    network and token code.
  - Point 8: a Debug osmatesd also reads `TestAccount`, a JSON `AccountStatus` its default names, and `release.sh`
    refuses an osmatesd that reads either default.
  - Point 9: the private package judges `validThrough` against a trusted clock that only the account service's times
    raise. `EditionLapse` gains `macLimit(holders:)`, `removedFromAccount(on:)` and `accountLocked`, which the account
    gives from the service's refusals.
  - Point 13: Account Settings comes first on a Mac whose Pro or Team lapsed, and on one whose account refused it.
  - Point 16 reads: the only code not here is payment, and the private package's network and token code.
  - Point 17: the agreement also covers the account, three Macs per person or seat, the renewal of Pro's year,
    activation files, what a signed-in Mac sends, and the account's checks among those that may not be worked around.
  - Point 18: the pane signs in and out, lists the account's Macs and imports an activation file.
  - `AccountBrowserSignIn` carries a `BrowserCallback`, which `WebAuthentication.authenticate(at:callback:)` takes:
    `.https(host:path:)` for the claimed address `https://account.osmates.com/oauth/callback/macos` when the app's
    signature names `webcredentials:account.osmates.com` in its associated domains, and `.customScheme("com.osmates")`
    for `com.osmates:/oauth/callback` otherwise. `SystemWebAuthentication` hands either to `ASWebAuthenticationSession`,
    and the app passes the address the session answered at to osmatesd unread.
- Points 8, 9, 10 and 19 are amended by [ADR-0212](0212-account-sign-in-and-entitlements.md) on 2026-11-28: a renewal
  paid after Pro's year ended starts on the day it is paid and pays for no time missed, so a release dated between that
  end and the payment runs Free, renewed or not. A license's first year starts at 0, so a release dated before the
  purchase runs as Pro.
  - Point 8: `Entitlement` holds `updateWindows`, Pro's years of updates as `UpdateWindow` values (`from` and `until`,
    both included), oldest first and apart, in place of a lone end. `updatesThrough` is the last one's `until`, derived
    and never stored, so the JSON carries the windows alone, and `lateRenewals` names each gap. `renewalPrice` comes
    with `updateWindows`.
  - Point 9: `EditionLapse` gains `releaseBetweenUpdates(ended:renewed:)`, a release dated in a gap, and
    `releaseBeforeListedUpdates(from:)`, one dated before the first year a token lists, which happens only when the
    token left the oldest out to fit the service's signing budget. Their words say that renewing doesn't change such a
    release and a later one dated within the current year runs as Pro.
    `releaseAfterUpdates` is a release dated after the last year. A renewal paid now covers releases dated from its
    payment on, never one already out, so its words say that a release from before that date runs as Pro and a
    renewal gives Pro to releases dated from the day it is paid.
  - Point 10 reads: `covers(released:)` holds when a release is dated within one of `updateWindows`, which keeps Pro on
    it for good, or when there are none. `UpdateWindow.lapse(released:in:)` names why another runs Free.
  - Point 19: `UpdateCoverage.within(_:)` carries the years, and Sparkle offers on its own only a release dated within
    one. A release dated in a gap, before the first year listed or past the last is left out, and Install Anyway takes
    it as Free. A release Sparkle lists is already out, so no renewal paid now gives it Pro, and Settings > Updates
    never offers one for it:
    - For a release in a gap or before the first year listed, it says that renewing doesn't change it, with no price.
    - For a release past the last year, it says that the release came out after the year of updates ended, so it
      runs as Free. A sentence of its own says that a renewal gives Pro to releases dated from the day it is paid,
      with what it costs when the account gives `renewalPrice`.
- On 2026-11-30 the amendment of 2026-11-28 by [ADR-0212](0212-account-sign-in-and-entitlements.md) is amended:
  OSMates signs in to the TablePro Account, which ADR-0212's amendment of 2026-11-30 records.
  - The context's last line reads: the account service exists at `account.tablepro.app`, the TablePro Account, and
    `api.osmates.com`, OSMates' API. This repository carries the account's ports, the browser step and the machine ID,
    and the private package carries the network and token code.
  - The claimed address is `https://account.tablepro.app/oauth/callback/osmates-macos`, when the app's signature names
    `webcredentials:account.tablepro.app` in its associated domains.
- Point 8 is amended on 2026-12-01: `Entitlement` has no `admitsStart(whileHolding:)`, which nothing called. The
  supervisor's `takePlace(for:name:isMacOS:canWait:pastEdition:)` judges a new start against `machineLimit`, counting
  the machines that hold a place and the starts waiting ahead of it in `StartLine`, and the line hands a waiting start
  on by the same count, so a machine that runs keeps its place.
- The amendment of 2026-11-11 is amended by [ADR-0216](0216-one-public-appcast-for-both-channels.md) on 2026-12-03: Sparkle's channels follow Include beta
  versions, whose default follows `OSMatesReleaseChannel`.
- Points 10 and 19 are amended by [ADR-0222](0222-pro-early-access-before-one-point-zero.md) on 2026-12-03: Pro
  bought before 1.0 is early access, whose year of updates waits for 1.0.0's release date. `Entitlement` gains
  `updatesFrom`, the release that starts the year while its date isn't known, only without `updateWindows`.
  - Point 10 reads: `covers(released:)` holds when a release is dated within one of `updateWindows`, or when there are
    none, which a year that waits has. Team, the beta and a year that waits have no end.
  - Point 19: no windows offers every release on both channels before 1.0. From 1.0 the year runs from 0 to 12 months
    after 1.0.0's date, and a later release is held back as for any Pro.
