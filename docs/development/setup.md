# Set up a development Mac

Install the tools and configure signing before you [build OSMates](building.md).

## Requirements

You need macOS 27 on an Apple silicon Mac, where every suite runs, Xcode 27.1 or later with Swift 6.4, [rustup](https://rustup.rs) for the guest agent, and
autoconf, automake and libtool (`brew install autoconf automake libtool`), with which the first build makes libtpms
for the engine's TPM ([ADR-0022](../adr/0022-hypervisor-tpm.md)). The first build downloads llvm-mingw, about
125 MB, into `.build/` to link the agent for Windows; `make lint` fetches it too, since the agent's build script
compiles its version resource with llvm-mingw's `windres` and takes the product version from `MARKETING_VERSION` in
`Configs/Shared.xcconfig`
([ADR-0089](../adr/0089-windows-agent-versioning-and-signing.md)). It also downloads WinFsp's 2 MB installer into
`.build/winfsp` and checks its SHA-256 against `ThirdParty/winfsp/component.json`, and six Debian packages, about
8 MB, into `.build/linux-sysroot.download`, against which llvm-mingw's clang builds the PipeWire helper the Linux agent
carries; `make lint` builds it too ([ADR-0246](../adr/0246-wayland-screens-through-the-screencast-portal.md)). Formatting uses
`xcrun swift-format` from the Xcode toolchain and `cargo fmt`. Package dependencies are resolved by Xcode and
SwiftPM, and the agent's by Cargo from `osmates-agent/Cargo.lock`; rustup installs the Rust toolchain that
`osmates-agent/rust-toolchain.toml` pins on first use.

The first build also makes the [renderer of accelerated Linux guests](building.md#renderer-for-accelerated-linux-guests).
It needs Xcode's Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`), up to 30 GB of free disk and these
tools:

```sh
brew install meson ninja cmake pkgconf python@3.14 llvm spirv-llvm-translator spirv-tools
```

The [SDKs and integrations](testing.md#sdks-and-integrations) need their own tools, and no Mac
([Change the SDKs or docs without a Mac](../../CONTRIBUTING.md#change-the-sdks-or-docs-without-a-mac)): Python 3.9 or
later for `sdk/python`, Python 3.11 or later for `integrations/hermes`, Node 22.18 or later for `sdk/typescript`, and
Ruby 2.6 or later for `integrations/vagrant`. `make test` runs the Python SDK's tests with the `python3` on your
PATH, and skips the others when their tool is missing. `make lint` checks the schemas with Python 3.11 to 3.14 and
skips the link check without lychee (`brew install lychee`).

## Signing

`Configs/Shared.xcconfig` sets the OSMates development team, and every target's bundle identifier starts with
`com.osmates`. `make build` signs automatically with that team. The worker has the Claim USB Accessory capability,
`com.apple.developer.accessory-access.usb`, which a provisioning profile must allow. Xcode makes it when it's signed in
to an account of the team, which `make` lets it do with `-allowProvisioningUpdates`
([ADR-0191](../adr/0191-usb-devices-of-the-mac-in-virtualization-machines.md)). A release signs with Developer ID
instead: see [Credentials](releasing.md#credentials).

Without an account of that team, you can:

- run `make check`, lint and the unit tests, which need no signing;
- build every program with `make build XCODEBUILD_FLAGS=CODE_SIGNING_ALLOWED=NO`, as CI does.

That unsigned build can't run machines. Its programs carry only the linker's ad hoc signature, without the
virtualization and hypervisor entitlements. Only the OSMates team can make the worker's profile for its `com.osmates`
identifier, and the project has no setting yet for another team's identifiers or for a worker without USB devices.

See also: [Development docs](index.md), [Troubleshooting](troubleshooting.md).
