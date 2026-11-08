# OSMates

Run Windows, Linux and macOS on your Mac. Script them, or let an AI agent drive.

OSMates is a Mac app for virtual machines. You make and run them in the app or with the `osmates` command, and your
agent gets the same machines over MCP.

Windows runs on OSMates' own engine, written in Swift on Apple's Hypervisor.framework. It presents the same virtual
hardware layout as QEMU's `virt` machine, so the standard EDK2 firmware and the virtio-win drivers run in Windows
unchanged. Linux and macOS run on Apple's Virtualization.framework. OSMates doesn't run or include QEMU.

Status: early development, no public build yet. [`docs/architecture.md`](docs/architecture.md) shows how the code is
organised, and [`docs/adr`](docs/adr) holds the decisions behind it.

## Using OSMates

The user guide is at https://osmates.com/docs. Each release publishes it from [`docs/guide`](docs/guide/index.md). Start
with [what isn't there yet](docs/guide/not-yet.md) and the [known issues](docs/guide/known-issues.md).

`osmates mcp` serves 41 tools over stdio. The `read-only` profile lists 13 of them, `operator` 36 and `full` all 41.
`osmatesd` holds each agent's session to its profile, whatever the client sends. An agent with a shell can run the
same tools as `osmates agent` commands instead, in the same kind of session. Each machine's network access can be
limited to the destinations you allow, or blocked; an agent can narrow it, and only you widen it.

`osmates mcp install` knows 14 clients, Claude Code, Codex and Gemini CLI among them. It prints the change before it
makes it. `--dry-run` prints it and stops.

## Requirements

OSMates needs macOS 27 or later on a Mac with Apple silicon. It uses public Apple APIs only, never asks for root and
installs no privileged helper.

To build it, you need:

- Xcode 27.1 or later, with Swift 6.4
- [rustup](https://rustup.rs) for the guest agent. The build installs the Rust toolchain that
  `osmates-agent/rust-toolchain.toml` pins.
- autoconf, automake and libtool for libtpms: `brew install autoconf automake libtool`

The first build also downloads llvm-mingw, about 125 MB, to link the Windows guest agent. Signing uses the development
team in `Configs/Shared.xcconfig`.

## Building and testing

```sh
make build          # builds and signs .build/xcode/Build/Products/Debug/OSMates.app, then syncs the String Catalogs
make test           # unit tests, then the fuzz corpus, the guest agent's tests, the appcast check and the cask check
make fuzz           # each fuzz target for FUZZ_SECONDS (60) with libFuzzer under AddressSanitizer (FUZZ_TARGETS=xhci,nvme-prp)
make build-tests    # builds the unit and UI tests as Xcode does, through the OSMates scheme's two test plans
make screenshots    # renders the shared views in light and dark, off screen, into .build/screenshots/<branch>
make integration    # end-to-end tests with real machines (builds the app, an agent variant, the state probe and the Linux test guest)
make update-variant # the next build of this tree, which the update tests swap in
make windows-base   # installs the Windows suite's base from OSMATES_WINDOWS_ISO, or names the one that matches
make macos-base     # installs the macOS suite's base from OSMATES_MACOS_IPSW, latest or a file, or names the one that matches
make uitest         # the app's UI tests, with Automation Mode on; OSMATES_WINDOWS_ISO and OSMATES_MACOS_IPSW add installs
make contract       # real MCP clients against a machine; they call models (CLIENTS=claude,codex,gemini,cursor,hermes)
make soak           # the release soak: a night of Windows restarts, cold boots and updates on a clone of the base
make agent          # builds only the guest agents, into .build/agent
make libtpms        # builds libtpms and OpenSSL's libcrypto for the TPM; every target that builds Swift does it first
make format         # formats the Swift sources with swift-format and the Rust sources with cargo fmt
make lint           # checks formatting, the interface conventions and catalog keys, and the guest agent with clippy
make check          # lint, then test
make docs-reference # docs/reference: the CLI and MCP reference, api.json and the schemas, from the build's osmates
make api-baseline   # the last release's reference into .build/api-baseline, which APIBaselineTests compare with
make cask-check     # the Homebrew cask through brew style, brew audit and livecheck; needs Homebrew
make release VERSION=0.2.0 CHANNEL=beta  # a notarized beta of this commit, with its appcast; see CONTRIBUTING
make sbom DMG=<image>                    # a disk image's SPDX document, with WinFsp's source beside it
make publish VERSION=0.2.0               # uploads that release to the bucket behind OSMATES_DOWNLOADS
make announce VERSION=0.2.0              # posts its notes to #osmates-releases on Discord
make clean          # removes .build, the package's build folder, libtpms and the agent's target folder
```

`make integration` registers the `osmatesd` LaunchAgent, its login job and Remote's helper for the run, then unregisters
them. Its first run downloads Alpine Linux into `.cache/` to build the test guest. `make uitest` does the same for the
UI tests, which use your library with machines of their own. Both refuse to run while a machine in your library starts
at login. Only one such run goes at a time for your user account. A second one says which checkout holds it, and waits.

In Xcode, Product > Test on the `OSMates` scheme runs the Swift unit tests through `UnitTests.xctestplan`. So do the
test tools of Xcode's MCP server. Run `make libtpms` once first, and again after `scripts/build/build-libtpms.sh` changes.

To try a build, register its background service and use its `osmates`. The guide has the rest:

```sh
APP=.build/xcode/Build/Products/Debug/OSMates.app
"$APP/Contents/MacOS/OSMates" --register-daemon    # or open the app; its first run registers it
"$APP/Contents/Helpers/osmates" status
```

## Layout

| Path | Contents |
|---|---|
| `OSMates/` | the app: the library with its machines, their snapshots and the agents' permissions, activity and recordings, its welcome, the creator, Settings, the menu bar extra, notifications and each machine's Settings window |
| `Icon/` | the app icon, an Icon Composer file the app and the worker share |
| `OSMatesUITests/` | the app's UI tests |
| `OSMatesWorker/` | the worker app; one instance runs one machine |
| `OSMatesDaemon/` | `osmatesd`, the per-user LaunchAgent, and the login job's property list |
| `OSMatesCLI/` | `osmates`, the command-line tool |
| `OSMatesRemoteHelper/` | `osmates-remoted`, Remote's helper, which serves MCP over HTTP on 127.0.0.1:7330 while Local is on, and its LaunchAgent's property list |
| `OSMatesSBOMTool/` | `osmates-sbom`, the build tool that writes the SPDX document of the app and of a release |
| `Packages/OSMatesKit/` | the shared modules (domain, use cases, adapters), their tests and the fuzz corpus |
| `osmates-agent/` | the guest agent, in Rust |
| `plugins/osmates/` | the Claude Code plugin: a skill that drives machines with `osmates agent` |
| `ThirdParty/` | one folder per component from another project: its license and notices, and `component.json` with its facts |
| `Configs/` | build settings shared by every target, and a release's export options |
| `scripts/` | building the test guest, the guest agent and a release |
| `docs/` | roadmap, architecture, threat model, decisions and spike reports; `guide/`, the user guide osmates.com publishes; `reference/`, the CLI and MCP reference the build writes |
| `.github/workflows/` | CI: lint, the API baseline, unit tests, an unsigned build, the generated reference, the schemas, the Xcode test build and the guides' links; the Homebrew cask's check; nightly client contract tests; the release on a `v*` tag, which moves the branch `site` |

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md).

## License

OSMates is released under the [MIT License](LICENSE), in source and in its official builds.

Help > Acknowledgments in the app lists every component OSMates links, carries or downloads. Each entry has its
license, where OSMates uses it and its notices, from the SPDX 2.3 document the build writes into the app. Each release
puts its SBOM, `OSMates-<version>.spdx.json`, beside its disk image, and its notes link it
([ADR-0087](docs/adr/0087-open-source-notices-and-sbom.md)). The components' licenses and facts are in
[`ThirdParty`](ThirdParty).

The app carries, unchanged, virtio-win's drivers for Windows guests (BSD 3-Clause) and the installer of WinFsp - Windows
File System Proxy, Copyright (C) Bill Zissimopoulos, <https://github.com/winfsp/winfsp> (GPLv3 with its exception for
free and open source software). Each release that carries it puts WinFsp's source, `winfsp-2.1-source.tar.gz`, an
archive of the tag `v2.1`, beside the disk image.

The app updates itself with Sparkle, <https://github.com/sparkle-project/Sparkle> (MIT, with the licenses its `LICENSE`
lists for the code it carries, such as bsdiff's BSD license). The command-line tool links Swift Argument Parser
(Apache 2.0 with its Runtime Library Exception). The worker links libtpms and OpenSSL's libcrypto.

The guest agents link Rust's standard library and their crates, with musl on Linux, the mingw-w64 runtime on Windows,
and LLVM's compiler-rt and libunwind. Windows machines boot EDK2 as Debian packages it in `qemu-efi-aarch64`, which
OSMates downloads on first use. Their Secure Boot keys and dbx are Microsoft's, from `microsoft/secureboot_objects`.
OSMates maps the time zone of your Mac to Windows' with Unicode CLDR's `windowsZones` (Unicode License V3).
