# ADR-0141: The license file is withdrawn, and OSMates says nothing about payment until paid editions are decided

- Status: proposed. Roadmap RL-03. Accepted once `SettingsUITests` passes under `make uitest`. Supersedes
  [ADR-0095](0095-companies-pay-per-user-for-official-builds-and-a-license-file-locks-nothing.md), but for the Settings
  window that keeps the tab it shows, which point 4 restates. Amends:
  - [ADR-0006](0006-project-structure-and-tooling.md): `OSMates/Info.plist` holds no type of a license file, and
    `make release` no longer checks `OSMatesLicensing` or the test key;
  - point 9 of [ADR-0100](0100-diagnostics-are-one-archive-of-text-that-the-app-and-the-cli-gather-alike.md): the
    license file leaves the list of secrets the archive never holds;
  - point 7 of [ADR-0103](0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md): part 3 has no `license-file`
    target;
  - [ADR-0106](0106-the-first-run-registers-osmatesd-and-makes-a-first-machine-in-one-click.md): of its addition to
    ADR-0095's point 7, the welcome's link to the terms of service stays; point 9 goes with the License pane;
  - point 1 of
    [ADR-0107](0107-agents-have-a-window-of-their-own-and-each-machines-settings-say-which-agents-may-use-it.md):
    Settings has no License tab;
  - point 4 of [ADR-0111](0111-the-menu-bar-extra-lists-running-machines-while-osmates-runs.md): an activation no
    longer reads a license;
  - point 3 of [ADR-0122](0122-a-file-opened-with-osmates-or-dropped-on-its-library-opens-the-creator-of-its-kind.md)
    and its amendment of ADR-0095's point 8: a `.osmateslicense` file is a file like any other, and `LicenseUITests`
    leaves its tests still to run;
  - [ADR-0130](0130-the-api-is-versioned-with-osmates-and-its-json-schemas-are-published.md): its amendment of
    ADR-0095's point 9 and point 5's `license --json` go with the command;
  - `docs/architecture.md`: `Licensing` leaves the use cases the app and the CLI run, and the rule on the use cases
    of the app, the CLI and the MCP tools loses its `Licensing` clause.
- Date: 2026-11-01
- Evidence: `make test` and `make build` without `OSMatesLicensing`; `make docs-reference` writes `cli.json` and
  `api.json` without `license`; `GuideTests` (`commandsAreInTheReference`, `everyPageIsInTheNavigation`,
  `siteLinksResolve`, `siteLinkProblemsAreTheSitesPages`), `ReferenceVocabularyTests`, `ThreatModelTests`,
  `APIBaselineTests` (no release to compare with); `git grep` for the withdrawn names finds only the third-party license
  code, the ADRs' history and the roadmap's line on this item. Group run 9 on main `bcc43a5b`:
  `IntegrationTests.APIOutputs.theHostsOutputs` passes with no `license` output; the built CLI exits 64 on
  `osmates license`, and the app's Info.plist exports no type. Still to run:
  `SettingsUITests.testAKeptTabThatIsGoneOpensGeneral` under `make uitest` (owner).

## Context

ADR-0095 gave a company a signed file that showed it paid for the official builds and locked nothing. In this
repository that was the `License` domain type, the `Licensing` use case with two ports, the `OSMatesLicensing` module
that only the app and the CLI linked, `LicenseModel`, Settings > License, `osmates license`, the exported type
`com.osmates.license`, `scripts/make-license-key.swift`, three checks in `make release`, `docs/guide/license.md`, and
the who-pays text in the README, the FAQ and the guide. Its points 11 to 16, the issuer, the checkout and the site's
pages, belong to the osmates.com repository.

On 2026-11-01 the owner withdrew the license file. Paid editions come later, with their own design and ADR, and
nothing replaces the file meanwhile. Nothing is released: no Mac holds a license file, and no stored `License` key
or Settings tab of `license` needs to be read.

## Decision

1. **Withdrawn.** Everything ADR-0095 added here goes:
   - Domain: `License`, `LicenseStanding`, `LicenseState`, `LicenseFile`, `LicenseError` and `Base64URL`, which only
     the license used.
   - Application: `Licensing`, `LicenseStore` and `LicenseVerifier`.
   - `OSMatesLicensing` (`SignedLicenseVerifier`, `IssuerKeys`, `PreferencesLicenseStore`, `LicenseFileReader`), its
     product, its tests and its golden files.
   - `LicenseModel`; `FakeLicenseFiles`, `FakeLicenseStore` and `FakeLicenseVerifier`.
   - The app: Settings > License, its strings, the library's install of an opened or dropped license file, and the
     exported and document types in `OSMates/Info.plist`.
   - The CLI: `osmates license` with `show`, `install` and `remove`, and their schemas.
   - `scripts/make-license-key.swift`; `make release`'s check of the RFC 8037 test key, `check_license_reach` and its
     check of the exported type.
   - `LicenseUITests`, `IntegrationTests.License`, `docs/guide/license.md`.
2. **No stub.** No flag, hidden command, placeholder pane or "coming soon" stays. Finder no longer offers OSMates for a
   `.osmateslicense` file, and one dropped on the library is an `OpenedFile` that nobody opens, as any file that is no
   ISO image or IPSW file (ADR-0122 point 3).
3. **Nothing about payment.** The app, the CLI, the MCP server, the guide and the README say nothing of a license file,
   a price, a payment or who pays until the paid editions' ADR. The FAQ's question on cost goes. The source and the
   official builds stay under the MIT License, as [ADR-0087](0087-open-source-notices-and-sbom.md) point 8 says, and the
   README, About and Acknowledgments keep saying so. The welcome keeps its link to the terms of service.
4. **Settings.** General, Updates and Privacy keep their order, and the window keeps the tab it shows, as ADR-0095
   point 7 made it. `SettingsPane` has no `license` case, so a kept `license` is no tab and `@AppStorage` gives General,
   its default.
5. **Diagnostics.** The manifest's list of what never goes in, the sheet, `osmates diagnostics --help` and the guide
   no longer name a license file.
6. **Layers.** `Licensing` leaves the use cases the app and the CLI run, and the architecture's rule on the use cases
   of the app, the CLI and the MCP tools loses its `Licensing` clause. The rule on `OSMatesLicensing` goes, and the
   rule on `OSMatesReports` takes its number.
7. **Reference.** `make docs-reference` writes `cli.json` and `api.json` without `license`, and
   `docs/reference/schemas/0/cli/license` goes. No release has shipped, so `make api-baseline` finds nothing to
   compare and the removed commands are no break.
8. **Threat model.** License files leave the app's untrusted input and SF-10 part 3's parsers.
9. **Kept.** The license policy of `OSMatesThirdParty`, the SPDX notices and Help > Acknowledgments are about the
   components' licenses. ADR-0095 stays as history, marked superseded.

## Not chosen

- Hiding the pane and the command behind a flag until paid editions come: code to build and test for a design that
  will be another.
- Keeping the who-pays text: it would state terms that are not decided.
- Reading a stored `License` key or a kept `license` tab: nothing is released.

## Consequences

- The app and the CLI link one module fewer, the CLI has one command fewer, and `make release` three checks fewer.
  `OSMatesReports` is the only module whose reach `make release` checks.
- Until the paid editions' ADR, nothing in OSMates says who pays, and a company has no file to show that it did.
- Paid editions start from nothing in this repository: their design names its own types, module, commands and checks.
- This repository no longer links `osmates.com/pricing`; the site's pages and issuer are the osmates.com repository's.
