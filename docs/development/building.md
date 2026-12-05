# Build OSMates

Build the app, its helpers and guest agents from the repository root after [setup](setup.md).

```sh
make build
APP=.build/xcode/Build/Products/Debug/OSMates.app
"$APP/Contents/MacOS/OSMates" --register-daemon
"$APP/Contents/Helpers/osmates" status
```

Opening the app also registers its background service on first launch. If another build is already registered,
follow [Troubleshooting](troubleshooting.md).

## Make targets

`make help` lists the targets. These build, maintain and package the app. The
[test targets](testing.md#test-targets) cover unit, UI, fuzz and guest tests.

| Command | What it does |
|---|---|
| `make build` | Build and sign `.build/xcode/Build/Products/Debug/OSMates.app`, then sync the String Catalogs. |
| `make edition` | Build the official app with its [private package](#editions), in `.build/xcode-official`. |
| `make agent` | Build the guest agents into `.build/agent`. |
| `make agent-variant` | Build agents with another protocol for integration tests. |
| `make update-variant` | Build the next app variant in `.build/xcode-update-variant` for update tests. |
| `make libtpms` | Build libtpms and OpenSSL's libcrypto for the TPM. Swift build targets make it first. |
| `make virgl` | Build the [renderer of accelerated Linux guests](#renderer-for-accelerated-linux-guests), with Vulkan. |
| `make format` | Format Swift with `swift-format` and Rust with `cargo fmt` and `rustfmt` for fuzz targets. |
| `make lint` | Check shell syntax, ADR indexing, formatting, interface rules, catalog keys, schemas, local links and the agent with clippy. |
| `make docs-reference` | Generate `docs/reference`: CLI and MCP reference, `api.json`, schemas and feature codes. |
| `make api-baseline` | Fetch the last release's API reference into `.build/api-baseline`. |
| `make cask-check` | Run Homebrew style, audit and livecheck on the cask. Requires Homebrew. |
| `make release VERSION=0.2.0 CHANNEL=beta` | Create a signed, notarized beta and appcast in `.build/release/0.2.0`. |
| `make sbom DMG=<image>` | Write the disk image's SPDX document and WinFsp source beside it. |
| `make publish VERSION=0.2.0` | Upload the prepared release to the bucket behind `OSMATES_DOWNLOADS`. |
| `make announce VERSION=0.2.0` | Post its notes to `#osmates-releases` on Discord. |
| `make clean` | Remove `.build`, the package build folder, libtpms, the renderer and the agent's `target` folder. |

## Shared framework

The app, the worker, `osmatesd`, `osmates` and `osmates-remoted` run the modules they share from one framework,
`OSMatesCore.framework` ([ADR-0220](../adr/0220-shared-framework-and-arm64e-helpers.md)):

- `Packages/OSMatesCore` holds those modules. Its one product, `OSMatesCore`, is a dynamic library: Xcode builds it as a
  versioned framework with the install name `@rpath/OSMatesCore.framework/Versions/A/OSMatesCore`, and `swift build`
  and `swift test` as `libOSMatesCore.dylib`. Every other module is in `Packages/OSMatesKit` and links statically into
  the programs that use it.
- The app's Embed Frameworks phase copies the framework into `Contents/Frameworks` and signs it with the app's identity.
  The other four programs link it and embed nothing. The UI tests' bundle embeds a copy of its own the same way, as
  its runner has the hardened runtime and no other copy it may load.
- Each program finds it through its own `@executable_path` rpaths: `@executable_path/../Frameworks` from
  `Contents/MacOS` and `Contents/Helpers`, and the worker its own `Frameworks` first, then
  `@executable_path/../../../../Frameworks`. A Debug build also gets `@loader_path` and
  `$(BUILT_PRODUCTS_DIR)/PackageFrameworks` from Xcode ahead of them. The copy there is signed by the linker alone, so
  library validation refuses it in a program with the hardened runtime and dyld goes on to the app's copy.
- `osmates-sbom` runs in the build from `$(BUILT_PRODUCTS_DIR)` and finds the framework in `PackageFrameworks` beside
  it, or beside it in an archive's build. It is a build tool that never ships, built without the hardened runtime, so
  it loads that copy.
- A Release build makes `osmatesd`, `osmates` and `osmates-remoted` `arm64e` alone, the app and the worker `arm64`, and
  the framework both, as every package. Xcode also builds packages for `arm64e.x1`, checked pointer arithmetic, which
  no program of OSMates takes, and for `x86_64`, as macOS 26.4 runs on Intel Macs; `make` passes
  `EXCLUDED_ARCHS="x86_64 arm64e.x1"` to `xcodebuild`, the one way to reach the packages' targets, so a Release build
  from Xcode's window carries both slices in the framework too. `Configs/Shared.xcconfig` keeps `x86_64` out of the
  project's own targets there. Debug builds `arm64`.
- Run `osmates` from the bundle or through a link to it, as `~/.local/bin/osmates` and the Homebrew cask do: dyld
  resolves `@executable_path` from the link's target. A copy outside the bundle doesn't find the framework.

## Editions

OSMates comes as Free, Pro and Team, and `osmatesd` decides each Mac's edition
([ADR-0164](../adr/0164-free-pro-and-team-editions.md)). A build from this repository is complete: it has no account
and sends nothing. Before 1.0.0 it runs everything, Debug builds and both channels included; from 1.0.0 it is Free. A
build with the private package below follows the editions through its account on every version and channel, a beta
before 1.0.0 included.

The official app adds a private package at `Packages/OSMatesEdition/Pro`, a submodule of the private repository
`osmates/pro`. Its entry in `.gitmodules` sets `update = none`, so a clone, `--recurse-submodules` included, and
`git submodule update` leave the folder empty, and `make build` never needs it. It is a SwiftPM package with the
product and module `OSMatesPro`, which depends on `../../OSMatesCore`, its tests also on `../../OSMatesKit` for
`OSMatesTesting`, and exports `OSMatesPro.account(_ context: AccountContext) -> any OfficialAccount`: the account that
decides the edition, which `osmatesd` hands its keychain service, this Mac's identity and
`~/Library/Application Support/OSMates/Account`. `osmatesd` links it statically, so it stays out of the shared
framework the other programs load ([Shared framework](#shared-framework)).
Without it, `osmatesd` reports that the build has no account, and refuses sign-in, the Macs, refresh and import with
`accountUnavailable`.

The committed `OSMates.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` is the build without the
private package, with 10 pins. A checkout with it resolves 3 more, the private package's own dependencies
swift-http-types, swift-openapi-runtime and swift-openapi-urlsession. Leave that change out of your commits.

The official build, with access to `osmates/pro`:

1. `git submodule update --init --checkout Packages/OSMatesEdition/Pro` checks out the commit that `HEAD` records.
   After a pull that records another, `git submodule update --checkout Packages/OSMatesEdition/Pro` follows it.
2. `make edition` builds in `.build/xcode-official`, apart from builds without it, and checks that `osmatesd` carries
   `OSMatesPro`. `make build` builds there too, without the check.
3. If it says Xcode built from a manifest it had read without the package, run `swift package purge-cache` and run
   `make edition` again. Xcode keeps a package manifest it has read by its text, so it may not see the folder appear
   or go until the cache is cleared. In Xcode, the same build needs the cache cleared too.

In a checkout with the private package, a Debug `osmatesd` follows the account too. There, the integration tests set
`TestEdition` to a Pro entitlement in `.cache/integration/pro-edition.json` for the run, and put back what it named
before as the run ends. If a run is cut short, the next run in any checkout clears it. Run the UI tests that need Pro
or more than two machines in a checkout without it, or set `TestEdition` to a Pro entitlement.

Tests choose an edition in a Debug build: write an `Entitlement` as JSON to a file, then run

```sh
defaults write com.osmates.OSMates.Daemon TestEdition <file>
launchctl kickstart -k gui/$(id -u)/com.osmates.OSMates.Daemon
```

`osmatesd` reads the default at its launch and the file at each check, so a change to the file shows at once.
`defaults delete com.osmates.OSMates.Daemon TestEdition` and the same `launchctl kickstart -k` go back to the build's
own. The UI tests of Settings > Account pass `-TestAppEdition <file>` to a Debug app instead, which then reads that
file in place of osmatesd's edition and leaves osmatesd's alone.

Tests choose the account the same way, with an `AccountStatus` as JSON in the `TestAccount` default of
`com.osmates.OSMates.Daemon`. `osmatesd` then answers the account from that file, read at each request, and never
reaches the account service or the keychain, even with the private package: Sign Out writes a signed-out status to the
file, and sign-in and import are refused. The edition is then `TestEdition`'s, or the build's own without an account.
`make release` stops if `osmatesd` reads `TestEdition` or `TestAccount`.

## Provisioning profiles

`make build` and `make edition` sign automatically. Only the worker gets a profile there, which Xcode makes for its USB
entitlement ([ADR-0191](../adr/0191-usb-devices-of-the-mac-in-virtualization-machines.md)).

The app gets a profile only in the official app's release
([ADR-0212](../adr/0212-account-sign-in-and-entitlements.md)):

- `Configs/Shared.xcconfig` leaves `OSMATES_APP_PROFILE` empty and sets `OSMATES_APP_ENTITLEMENTS` to
  `OSMates/OSMates.entitlements`.
- `make release` sets them to the Developer ID profile `OSMates Developer ID` and
  `OSMates/OSMatesOfficial.entitlements`, which adds `webcredentials:account.tablepro.app`,
  `applinks:account.tablepro.app` and `applinks:osmates.com` as associated domains.
- macOS refuses to launch an app that claims associated domains without a profile that allows them, so leave both
  settings as they are in any other build.
- Without the domains, sign-in in the browser comes back at `com.osmates:/oauth/callback`. The official release comes
  back at `https://account.tablepro.app/oauth/callback/osmates-macos`.
- Without the domains, an agent's client gets a question's `osmates://approval/<id>` link. The official release gives
  `https://osmates.com/approval/<id>`, and `make release` stops until osmates.com serves the association file for it
  ([ADR-0077](../adr/0077-agent-permissions-approvals-and-leases.md) point 8).

[Signing credentials](releasing.md#signing-credentials) says how to make the profiles.

## Renderer for accelerated Linux guests

`make virgl` runs `scripts/build/build-virgl.sh`, which builds into `Packages/OSMatesKit/Frameworks`:

- `CVirgl.xcframework`: virglrenderer, with vrend and Venus' proxy, and libepoxy as one static library with a module
  map, and the Vulkan headers the loader builds against as the module `CVulkan`, for the KosmicKrisp tests.
- `libEGL.xcframework` and `libGLESv2.xcframework`: ANGLE's libraries on Metal.
- `libvulkan.xcframework` and `libvulkan_kosmickrisp.xcframework`: the Khronos Vulkan loader and Mesa's KosmicKrisp.
- `RenderServer`: virglrenderer's render server, `virgl_render_server`, and `kosmickrisp_icd.json`, the loader's
  manifest of the driver.

The libraries are dynamic and signed ad hoc. The worker's bundle embeds them in `Contents/Frameworks`, where libepoxy
finds ANGLE's by name and the render server the loader through its rpath; the render server in `Contents/Helpers`, and
the manifest in `Contents/Resources/vulkan/icd.d`. The revisions and checksums are in `ThirdParty/angle`,
`ThirdParty/libepoxy`, `ThirdParty/virglrenderer`, `ThirdParty/venus-protocol`, `ThirdParty/mesa` and
`ThirdParty/vulkan-loader`. virglrenderer and Mesa come from OSMates' forks, with OSMates' changes as commits on their
`osmates` branches; the script applies no patches ([Forks](../../ThirdParty/README.md#forks)). The script needs:

- Meson, Ninja, CMake and pkg-config: `brew install meson ninja cmake pkgconf`.
- CPython 3.10 to 3.14 on the `PATH`, such as `brew install python@3.14`. The script installs Mako, MarkupSafe,
  packaging and PyYAML from `scripts/build/virgl-requirements.txt`, checked by their SHA-256, into
  `.build/virgl/python`.
- LLVM, SPIRV-LLVM-Translator and SPIRV-Tools for Mesa's OpenCL C compiler, of the same LLVM version:
  `brew install llvm spirv-llvm-translator spirv-tools`. Homebrew keeps LLVM off the `PATH`; the script finds it
  through `brew --prefix llvm`, or `LLVM_CONFIG` names its `llvm-config`. They build the driver's own shaders and stay
  out of the driver.
- Xcode's Metal Toolchain: `xcodebuild -downloadComponent MetalToolchain`.
- Up to 30 GB of free disk. The script fetches depot_tools, then ANGLE and its dependencies with gclient, into
  `.build/virgl` and keeps them for the next build, with the caches and state of depot_tools' tools;
  `rm -rf .build/virgl` frees the space.

It stops at the first missing tool with the command that installs it, keeps each step's output in `.build/virgl/logs`,
and replaces the outputs only once all of them are built.

See [Releasing](releasing.md) for credentials and publishing, [Guest agent development](guest-agent.md) for its builds,
and [Writing docs](docs.md) for generated reference updates.

## Tests in Xcode

Follow [Unit tests](testing.md#unit-tests) for the Xcode scheme and its build prerequisites.

See also: [Development docs](index.md), [Code conventions](conventions.md).
