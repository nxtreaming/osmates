---
status: accepted
date: 2026-10-06
---

# ADR-0006: Committed Xcode project, one local package, swift-format and a Makefile

## Context

The product is four bundles (an app, an embedded helper app, a LaunchAgent tool and a CLI) with their own
entitlements and copy phases. SwiftPM cannot build a macOS app bundle, so an Xcode project is required.

A survey of 23 open-source macOS apps showed:

- 22 commit their Xcode project; the 9 created or converted since Xcode 16 use synchronized ("buildable")
  folders;
- one uses a generator (XcodeGen) and commits its output too; none uses Tuist.

Apple's documentation recommends local Swift packages for shared code. Apple's Swift repositories (container,
containerization, swift-nio, swift-build and others) format with `swift format`, which ships in the toolchain.
Its multi-binary Swift projects (container, containerization) drive their builds with a Makefile over
`scripts/`.

## Decision

- **Project file.** `OSMates.xcodeproj` is committed, with one synchronized folder per target and a shared
  scheme. Adding a source file needs no project change. Move it to the JSON `project.xcproj` format once Xcode
  27.2 is released.
- **Layout.** One top-level folder per target, named after the target: `OSMates`, `OSMatesWorker`,
  `OSMatesDaemon`, `OSMatesCLI`. Shared code lives in `Packages/OSMatesKit` with `Sources/<Module>` and
  `Tests/<Module>Tests`. Modules carry the `OSMates` prefix, because a module named after an Apple framework
  would shadow it.
- **Build settings.** Settings shared by every target live in `Configs/Shared.xcconfig`. Target settings live on
  the target, and Info.plist content comes from `INFOPLIST_KEY_*` settings.
- **Formatting.** `swift format` with `.swift-format` at the root; `make lint` runs it in strict mode.
- **Automation.** A `Makefile` is the single entry point: `build`, `test` and its parts (`test-swift`,
  `test-repository`, `test-timing`, `test-fuzz-corpus`, `test-agent`, `test-scripts`, `test-sdk`), `integration`,
  `format`, `lint`, `check`. Longer procedures live in `scripts/`.
- **Tests.** Unit tests use Swift Testing in the package. End-to-end tests against a signed build are the
  `OSMatesIntegrationTests` target of `Packages/OSMatesIntegration`, a package of their own that depends on
  OSMatesKit by path, so the unit tests build without them; `make integration` runs them.
- **CI.** GitHub Actions runs the lint, the package's tests, the agent's and the scripts' tests, the SDKs' suites, an
  unsigned `make build` and a build of the integration suites as parallel jobs, the macOS ones on the `xcode-27`
  runner, which runs macOS 27. Integration tests stay local, because they need a signing identity and real VMs.

## Consequences

The repository builds with stock Xcode and the toolchain alone, with no Homebrew tool. Project-file changes
are rare and small. A new target needs an edit in Xcode, or of `project.pbxproj` by hand, plus a new folder.

## Amendments

- Project file, automation, tests and CI are amended by [ADR-0038](0038-xcode-test-plan.md): the package
  becomes a folder in the project, the scheme uses `UnitTests.xctestplan`, and CI builds the plan with
  `make build-tests`; Make remains the test reference.
- Build settings are amended by [ADR-0077](0077-agent-permissions-approvals-and-leases.md): the app's
  Info.plist file keeps its URL scheme, which no `INFOPLIST_KEY_` setting carries.
- Build settings, automation and CI are amended by [ADR-0083](0083-notarized-releases-and-sparkle-updates.md):
  `CFBundleVersion` is `MARKETING_VERSION`, the Info.plist file keeps Sparkle's keys, and `make release`,
  `make publish` and a release action on tags make releases.
- Layout and automation are amended by [ADR-0087](0087-open-source-notices-and-sbom.md): a build tool target,
  `OSMatesSBOMTool`, which no bundle carries, a build phase that writes the app's SPDX document, and
  `make sbom`.
- Build settings, automation and CI are amended by
  [ADR-0092](0092-publishing-docs-with-each-release.md):
  `make docs-reference` writes `docs/reference` from the build, and CI checks that it is what the build prints
  and that the guides' links resolve; the shared setting `OSMATES_RELEASE_CHANNEL`, which
  `make release CHANNEL=beta` sets, goes into the app's Info.plist file and into the worker's, a file of its
  own, as `OSMatesReleaseChannel`, which no `INFOPLIST_KEY_` setting carries.
- Build settings and automation are amended by
  [ADR-0095](0095-paid-builds-and-license-files.md): the
  Info.plist file keeps the license file's exported type and the app's document type, which no
  `INFOPLIST_KEY_` setting carries, and `make release` checks that only the app and `osmates` carry
  `OSMatesLicensing` and that no Release binary carries the test key.
- Layout and automation are amended by [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md):
  `make fuzz` and `scripts/build/fetch-libfuzzer.sh`, the fuzz corpus in `Packages/OSMatesKit/Fuzz`, and
  `make test`'s second `swift test`, of the fuzz suites, after the unit tests.
- Build settings are amended by
  [ADR-0122](0122-file-opening-selects-machine-creator.md): the
  Info.plist file imports ISO images and IPSW files and lists them as a document type the app views, at rank
  Alternate.
- Layout, automation and CI are amended by
  [ADR-0130](0130-api-versioning-and-published-json-schemas.md): the module
  `OSMatesAPI`, `make api-baseline`, `scripts/check/check-schemas.py` with `scripts/check/jsonschema-requirements.txt`,
  and CI's API baseline step and Schemas job.
- Build settings and automation are amended by
  [ADR-0141](0141-license-files-and-payment-messages-removed.md):
  the Info.plist file keeps no type of a license file, and `make release` checks neither `OSMatesLicensing`
  nor the test key.
- Layout is amended on 2026-11-03 with point 4 of
  [ADR-0093](0093-daemon-updates-restore-running-machines.md): the target
  `OSMatesRemoteHelper`, built as `osmates-remoted` into `Contents/Helpers`, with its LaunchAgent's property
  list.
- Amended by [ADR-0150](0150-local-mcp-over-authenticated-http.md) on
  2026-11-04: the package's first dependencies, swift-nio and swift-nio-transport-services at exact versions
  with what they take in; the target `OSMatesRemote`, linked only by `OSMatesRemoteHelper`, which becomes a
  composition root.
- Amended by
  [ADR-0151](0151-mac-pairing-and-remote-machine-control.md) on
  2026-11-04: swift-certificates, swift-asn1 and swift-crypto join the package, linked into `osmates-remoted`
  alone with NIOWebSocket.
- Amended by [ADR-0164](0164-free-pro-and-team-editions.md) on 2026-11-10: the project has a second local package, `Packages/OSMatesEdition`, which only
  osmatesd links and which adds the official app's private package at `Packages/OSMatesEdition/Pro` when a checkout has
  it. A checkout with it builds in `.build/xcode-official`; `make edition` builds the official app and checks it, and
  `make release` of the default channel needs it.
- Layout and build settings are amended by [ADR-0220](0220-shared-framework-and-arm64e-helpers.md) on 2026-12-03: a
  third local package, `Packages/OSMatesCore`, holds the modules a helper shares with another program, and its one
  dynamic product is `OSMatesCore.framework`, which the app embeds and every program links through `@executable_path`
  rpaths; their tests stay in `Packages/OSMatesKit`.
- CI is amended by [ADR-0229](0229-public-repository-under-mit.md) on 2026-12-05: CI also runs by hand, adds the
  Sign-off job for pull requests, pins every action to a commit, keeps no token in its checkouts and saves the libtpms
  and GPU renderer caches as soon as each is built; `.github/dependabot.yml` proposes new action versions weekly.
