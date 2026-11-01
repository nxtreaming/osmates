# OSMates

A native macOS app that runs macOS, Linux and Windows virtual machines on Apple silicon and lets AI agents
operate them over MCP. OSMates uses public Apple APIs only.

Status: early development. See [`docs/architecture.md`](docs/architecture.md) for how the code is
organised and [`docs/adr`](docs/adr) for the decisions behind it.

## Using OSMates

The user guide is at https://osmates.com/docs, published from [`docs/guide`](docs/guide/index.md) at each release:
installing, the app, Windows, Linux and macOS machines, snapshots, files, networks, AI agents and the command line.

## Requirements

- macOS 27 or later on a Mac with Apple silicon
- Xcode 27.1 or later (Swift 6.4)
- [rustup](https://rustup.rs), for the guest agent; the build installs the Rust toolchain that
  `osmates-agent/rust-toolchain.toml` pins
- autoconf, automake and libtool (`brew install autoconf automake libtool`), to build libtpms

Signing uses the development team in `Configs/Shared.xcconfig`.

## Building and testing

```sh
make build          # builds and signs .build/xcode/Build/Products/Debug/OSMates.app
make test           # unit tests of the shared modules, then their fuzz corpus, the guest agent and the release's appcast check
make fuzz           # each fuzz target for FUZZ_SECONDS (60) with libFuzzer under AddressSanitizer (FUZZ_TARGETS=xhci,nvme-prp)
make build-tests    # builds the unit tests as Xcode does, through the OSMates scheme's test plan
make integration    # end-to-end tests with real VMs (builds the app, an agent variant, the state probe and the Linux test guest)
make windows-base   # installs the Windows suite's base from OSMATES_WINDOWS_ISO, or names the one that matches
make macos-base     # installs the macOS suite's base from OSMATES_MACOS_IPSW, latest or a file, or names the one that matches
make uitest         # the app's UI tests, with Automation Mode on; OSMATES_WINDOWS_ISO and OSMATES_MACOS_IPSW add installs
make contract       # real MCP clients against a machine; they call models (CLIENTS=claude,codex,gemini,cursor,hermes)
make soak           # the release soak: a night of Windows restarts, cold boots and updates on a clone of the base
make agent          # builds only the guest agents, into .build/agent
make libtpms        # builds libtpms and OpenSSL's libcrypto for the TPM; build, build-tests and test do it first
make format         # formats the Swift sources with swift-format and the Rust sources with cargo fmt
make lint           # checks formatting, and the guest agent with clippy
make check          # lint and unit tests
make docs-reference # docs/reference: the CLI and MCP reference, api.json and the schemas, from the build's osmates; CI checks it is committed
make api-baseline   # the last release's reference into .build/api-baseline, which APIBaselineTests compare with
make release VERSION=0.2.0   # a notarized release of this commit, with its appcast; CONTRIBUTING lists what it needs
make publish VERSION=0.2.0   # uploads that release to downloads.osmates.com
```

`make integration` registers the `osmatesd` LaunchAgent and its login job for the duration of the run and unregisters
them afterwards. The first run downloads Alpine Linux into `.cache/` to build the test guest. `make uitest` does the
same for the UI tests, which use your library with machines of their own. Both refuse to run while a machine in your
library starts at login. One such run goes at a time for your user account; a second one says which checkout holds it
and waits.

In Xcode, Product > Test on the `OSMates` scheme runs the Swift unit tests through `UnitTests.xctestplan`, and so do
the test tools of Xcode's MCP server. Run `make libtpms` once first, and again after `scripts/build-libtpms.sh`
changes.

To try a build, register its background service and use its `osmates`; the guide has the rest:

```sh
APP=.build/xcode/Build/Products/Debug/OSMates.app
"$APP/Contents/MacOS/OSMates" --register-daemon    # or open the app; a first run registers it by itself
"$APP/Contents/Helpers/osmates" status
```

## Layout

| Path | Contents |
|---|---|
| `OSMates/` | the app: the library, its welcome, the creator, Settings, and each machine's Snapshots and Settings windows |
| `OSMatesUITests/` | the app's UI tests |
| `OSMatesWorker/` | the worker app; one instance runs one VM |
| `OSMatesDaemon/` | `osmatesd`, the per-user LaunchAgent, and the login job's property list |
| `OSMatesCLI/` | `osmates`, the command-line tool |
| `OSMatesSBOMTool/` | `osmates-sbom`, the build tool that writes the app's SPDX document and a release's |
| `Packages/OSMatesKit/` | shared modules (domain, use cases, adapters) and their tests |
| `osmates-agent/` | the guest agent, in Rust |
| `plugins/osmates/` | the Claude Code plugin: the MCP server and a skill |
| `ThirdParty/` | one folder per component from another project: its license and notices, and `component.json` with its facts |
| `Configs/` | build settings shared by every target, and a release's export options |
| `scripts/` | building the test guest, the guest agent and a release |
| `docs/` | roadmap, architecture, decisions, spike reports; `guide/`, the user guide osmates.com publishes; `reference/`, the CLI and MCP reference the build writes; `releases/`, each release's notes |
| `.github/workflows/` | CI: lint, unit tests, unsigned build, the generated reference, test build for Xcode, the guides' links; nightly client contract tests; the release on a `v*` tag, which moves the branch `site` |

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md).

## License

OSMates is released under the [MIT License](LICENSE), in source and in its official builds. Companies pay per user for
the official builds from osmates.com: [pricing](https://osmates.com/pricing). Nothing in the app is locked without a
license.

Help > Acknowledgments in the app lists every component OSMates links, carries or downloads, with its license, where
OSMates uses it and its notices, from the SPDX 2.3 document the build writes into the app. Each release puts its SBOM,
`OSMates-<version>.spdx.json`, beside its disk image on `downloads.osmates.com`, and its notes link it
([ADR-0087](docs/adr/0087-open-source-notices-and-sbom.md)). The components' licenses and facts are in
[`ThirdParty`](ThirdParty).

The app carries, unchanged, virtio-win's drivers for Windows guests (BSD 3-Clause) and the installer of WinFsp - Windows
File System Proxy, Copyright (C) Bill Zissimopoulos, <https://github.com/winfsp/winfsp> (GPLv3 with its exception for
free and open source software). Each release that carries it puts WinFsp's source, `winfsp-2.1-source.tar.gz`, an
archive of the tag `v2.1`, beside the disk image. The app updates itself with Sparkle,
<https://github.com/sparkle-project/Sparkle> (MIT, with the licenses its `LICENSE` lists for the code it carries, such
as bsdiff's BSD license). The worker links libtpms and OpenSSL's libcrypto, the guest agents Rust's standard library
and their crates, and a Windows machine's Secure Boot keys and dbx are Microsoft's, from `microsoft/secureboot_objects`.
OSMates maps a Mac's time zone to Windows' with Unicode CLDR's `windowsZones` (Unicode License V3).
