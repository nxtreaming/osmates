# Repository layout

Find the app targets, shared modules, tests and supporting files here. Use [Where code goes](conventions.md#where-code-goes) to place a change.

| Path | Contents |
|---|---|
| `OSMates.xcodeproj/` | Committed project, with synchronized target folders and the package in a Packages group; one scheme. |
| `UnitTests.xctestplan`, `UITests.xctestplan` | The scheme's unit and UI test plans; see [Testing](testing.md). |
| `Makefile` | Task entry points; see [Building](building.md#make-targets) and [Testing](testing.md#test-targets). |
| `OSMates/` | the app: the library with its machines, their snapshots and the agents' permissions, credentials, activity and recordings, its welcome, the creator and its setup assistant, Settings, the menu bar extra, notifications, each machine's Settings window and the Agent windows of the person's own agent |
| `Icon/` | the app icon, an Icon Composer file the app and the worker share |
| `OSMatesUITests/` | the app's UI tests |
| `OSMatesWorker/` | the worker app; one instance runs one machine |
| `OSMatesDaemon/` | `osmatesd`, the per-user LaunchAgent, and the login job's property list |
| `OSMatesCLI/` | `osmates`, the command-line tool |
| `OSMatesRemoteHelper/` | `osmates-remoted`, Remote's helper, which serves MCP over HTTP on 127.0.0.1:7330 while Local is on, and its LaunchAgent's property list |
| `OSMatesSBOMTool/` | `osmates-sbom`, the build tool that writes the SPDX document of the app and of a release |
| `Packages/OSMatesEdition/` | the official app's edition: `OfficialEdition`, which only `osmatesd` links, and `Pro`, the private package only the official build's checkout has ([Editions](building.md#editions)) |
| `Packages/OSMatesKit/` | `Sources/<Module>` and `Tests/<Module>Tests`; `Fuzz/<target>` holds seeds and fixed findings; screenshot suites are in `Tests/OSMatesInterfaceTests/Screenshots` |
| `osmates-agent/` | the guest agent, in Rust; `macos/` has its app metadata, launchd jobs and installer scripts, and `macos/capture/` the Swift package of `osmates-capture`; `src/lib.rs` exposes parsers and `src/tree/` the accessibility code; `fuzz/` is the cargo-fuzz crate |
| `plugins/osmates/` | the agent plugin: a skill for `osmates agent`; `.claude-plugin/` is its marketplace |
| `sdk/` | the SDKs for programs that drive machines: `python/`, the `osmates` package, and `typescript/`, `@osmates/sdk`, each with its computer-use drivers, examples and tests ([ADR-0182](../adr/0182-outside-programs-drive-the-command-line.md)) |
| `integrations/` | other tools' plugins: `vagrant/`, the `vagrant-osmates` provider gem, and `hermes/`, Hermes Agent's terminal backend on the Python SDK |
| `ThirdParty/` | one folder per component from another project: its license and notices, and `component.json` with its facts |
| `Configs/` | build settings shared by every target, and a release's export options |
| `scripts/` | `build/` for build inputs, `check/` for checks, `test/` for test tools, `release/` for publishing and `probes/` for platform diagnostics |
| `docs/` | architecture, threat model, decisions and development docs; `guide/`, the user guide osmates.com publishes; `reference/`, the generated CLI and MCP reference with `api.json` and `schemas/<major>/`; `releases/`, release notes; `soak/`, release soak records by chip; `legal/`, the official app's license agreement and the trademark policy, which osmates.com publishes |
| `.github/workflows/` | [CI checks](testing.md#ci-checks), nightly [client contract tests](guest-tests.md#client-contract-tests) on a self-hosted runner, and [release automation](releasing.md#build-and-publish) |

## Target metadata

Each target folder is named after its target. Its entitlements are in `<Target>.entitlements`.
The official app's release signs the app with `OSMates/OSMatesOfficial.entitlements` instead (see
[Provisioning profiles](building.md#provisioning-profiles)).
Most Info.plist values come from `INFOPLIST_KEY_*` build settings. These entries use explicit plist files:

- `OSMates/Info.plist` holds the URL scheme and document types for ISO images and IPSW files
  ([ADR-0122](../adr/0122-file-opening-selects-machine-creator.md)).
  It also holds Sparkle's feed, key and checks. Only `make release` sets the feed and key through
  `OSMATES_FEED_URL` and `SPARKLE_PUBLIC_ED_KEY`
  ([ADR-0083](../adr/0083-notarized-releases-and-sparkle-updates.md),
  [ADR-0154](../adr/0154-beta-updates-and-release-announcements.md)).
- The app and worker plists both hold `OSMatesReleaseChannel`, from `OSMATES_RELEASE_CHANNEL`.
  `make release CHANNEL=beta` sets that value
  ([ADR-0092](../adr/0092-publishing-docs-with-each-release.md)).

See [Releasing](releasing.md#version-and-notes) for version settings.
Executables have lowercase Unix names (`osmates`, `osmatesd`). Targets and modules use the `OSMates` prefix
so a module never shadows an Apple framework's name.

See also: [Development docs](index.md), [Architecture](../architecture.md), [Building](building.md).
