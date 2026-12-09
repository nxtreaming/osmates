# Repository layout

Find the app targets, shared modules, tests and supporting files here. Use [Where code goes](conventions.md#where-code-goes) to place a change.

| Path | Contents |
|---|---|
| `README.md`, `CONTRIBUTING.md`, `SECURITY.md`, `CODE_OF_CONDUCT.md` | the project's front page, how to contribute, how to report a vulnerability and the code of conduct |
| `LICENSE`, `TRADEMARKS.md` | the MIT License of the code, and the trademark policy for the OSMates name and icon, which osmates.com publishes too |
| `.gitleaks.toml`, `.mailmap` | gitleaks' rules without the test fixtures and public values it would flag, and one name for the author's spellings in `git shortlog` |
| `OSMates.xcodeproj/` | Committed project, with synchronized target folders and the local packages in a Packages group; one scheme. |
| `UnitTests.xctestplan`, `UITests.xctestplan` | The scheme's unit and UI test plans; see [Testing](testing.md). |
| `Makefile` | Task entry points; see [Building](building.md#make-targets) and [Testing](testing.md#test-targets). |
| `OSMates/` | the app: the Welcome window, the library with its machines, their snapshots and the agents' permissions, credentials, activity and recordings, the creator and its setup assistant, Settings, the menu bar extra, notifications, each machine's Settings window and the Agent windows of the person's own agent |
| `Icon/` | the app icon, an Icon Composer file the app and the worker share |
| `OSMatesUITests/` | the app's UI tests |
| `OSMatesWorker/` | the worker app; one instance runs one machine |
| `OSMatesAppLauncher/` | `OSMates App.app`, the template osmatesd copies into a launcher for each app of a Windows machine |
| `OSMatesDaemon/` | `osmatesd`, the per-user LaunchAgent, and the login job's property list |
| `OSMatesCLI/` | `osmates`, the command-line tool |
| `OSMatesRemoteHelper/` | `osmates-remoted`, Remote's helper, which serves MCP over HTTP on loopback port 7330 while Local is on, and its LaunchAgent's property list |
| `OSMatesSBOMTool/` | `osmates-sbom`, the build tool that writes the SPDX document of the app and of a release |
| `Packages/OSMatesCore/` | `Sources/<Module>` of the modules a helper shares with another program, the one product `OSMatesCore`, which the app embeds as `OSMatesCore.framework` ([ADR-0220](../adr/0220-shared-framework-and-arm64e-helpers.md)); no tests of its own |
| `Packages/OSMatesEdition/` | the official app's edition: `OfficialEdition`, which only `osmatesd` links, and `Pro`, the private package only the official build's checkout has ([Editions](building.md#editions)) |
| `Packages/OSMatesKit/` | `Sources/<Module>` of every other module, and `Tests/<Module>Tests` of both packages; `Fuzz/<target>` holds seeds and fixed findings; `Frameworks/` the binary targets `make libtpms`, `make virgl` and `make dxmt` build; the fixture models the interface tests share are in `Tests/OSMatesInterfaceTests/Fixtures` |
| `osmates-agent/` | the guest agent, in Rust; `macos/` has its app metadata, launchd jobs and installer scripts, and `macos/capture/` the Swift package of `osmates-capture`; `src/lib.rs` exposes parsers and `src/tree/` the accessibility code; `fuzz/` is the cargo-fuzz crate |
| `plugins/osmates/` | the agent plugin: a skill for `osmates agent`, which `osmates mcp` also serves; `.claude-plugin/` is its marketplace |
| `sdk/` | the SDKs for programs that drive machines: `python/`, the `osmates` package, and `typescript/`, `@osmates/sdk`, each with its computer-use drivers, examples and tests ([ADR-0182](../adr/0182-outside-programs-drive-the-command-line.md)) |
| `integrations/` | other tools' plugins: `vagrant/`, the `vagrant-osmates` provider gem, and `hermes/`, Hermes Agent's terminal backend on the Python SDK |
| `ThirdParty/` | one folder per component from another project: its license and notices, and `component.json` with its facts |
| `Configs/` | build settings shared by every target, and a release's export options |
| `scripts/` | `build/` for build inputs, `check/` for checks, `test/` for test tools, `release/` for publishing and `probes/` for platform diagnostics |
| `docs/` | architecture, threat model, decisions and development docs; `reference/`, the generated CLI and MCP reference with `api.json`, `schemas/<major>/` and `requirements.json`; `releases/`, release notes; `soak/`, release soak records by chip; `legal/`, the official app's license agreement, which osmates.com publishes |
| `.github/` | `workflows/ci.yml` and `workflows/cask.yml`, the [CI checks](testing.md#ci-checks); `dependabot.yml`, which proposes new versions of the actions they pin; the issue forms and the pull request template |

## Target metadata

Each target folder is named after its target. Its entitlements are in `<Target>.entitlements`.
The official app's release signs the app with `OSMates/OSMatesOfficial.entitlements` instead (see
[Provisioning profiles](building.md#provisioning-profiles)).
Most Info.plist values come from `INFOPLIST_KEY_*` build settings. These entries use explicit plist files:

- `OSMates/Info.plist` holds the URL scheme and document types for ISO images and IPSW files
  ([ADR-0122](../adr/0122-file-opening-selects-machine-creator.md)).
  It also holds Sparkle's feed, key and checks. The feed is the same public appcast in every build
  ([ADR-0216](../adr/0216-one-public-appcast-for-both-channels.md)). Only the release sets the key through
  `SPARKLE_PUBLIC_ED_KEY`, so no other build checks for updates
  ([ADR-0083](../adr/0083-notarized-releases-and-sparkle-updates.md)).
- The app and worker plists both hold `OSMatesReleaseChannel`, from `OSMATES_RELEASE_CHANNEL`, which the release sets
  to `beta` for a beta tag ([ADR-0092](../adr/0092-publishing-docs-with-each-release.md)).

See [Releasing](releasing.md#version-and-notes) for version settings.
Executables have lowercase Unix names (`osmates`, `osmatesd`). Targets and modules use the `OSMates` prefix
so a module never shadows an Apple framework's name.

See also: [Development docs](index.md), [Architecture](../architecture.md), [Building](building.md).
