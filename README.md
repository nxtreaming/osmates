# OSMates

A native macOS app that runs macOS, Linux and Windows virtual machines on Apple silicon and lets AI agents
operate them over MCP. OSMates uses public Apple APIs only.

Status: early development. See [`docs/architecture.md`](docs/architecture.md) for how the code is
organised and [`docs/adr`](docs/adr) for the decisions behind it.

## Requirements

- macOS 27 on an Apple silicon Mac
- Xcode 27.1 or later (Swift 6.4)
- [rustup](https://rustup.rs), for the guest agent; the build installs the Rust toolchain that
  `osmates-agent/rust-toolchain.toml` pins
- autoconf, automake and libtool (`brew install autoconf automake libtool`), to build libtpms

Signing uses the development team in `Configs/Shared.xcconfig`.

## Building and testing

```sh
make build          # builds and signs .build/xcode/Build/Products/Debug/OSMates.app
make test           # unit tests of the shared modules and the guest agent
make integration    # end-to-end tests with real VMs (builds the app and the Linux test guest first)
make agent          # builds only the guest agents, into .build/agent
make libtpms        # builds libtpms and OpenSSL's libcrypto for the TPM; build and test do it first
make format         # formats the Swift sources with swift-format and the Rust sources with cargo fmt
make lint           # checks formatting, and the guest agent with clippy
make check          # lint and unit tests
```

`make integration` registers the `osmatesd` LaunchAgent for the duration of the run and unregisters it
afterwards. The first run downloads Alpine Linux into `.cache/` to build the test guest.

To use a build by hand:

```sh
APP=.build/xcode/Build/Products/Debug/OSMates.app
"$APP/Contents/MacOS/OSMates" --register-daemon    # or open the app and choose Register
OSMATES="$APP/Contents/Helpers/osmates"
"$OSMATES" status
"$OSMATES" vm images                                     # images machines can be made from
"$OSMATES" vm create dev --memory 4G --disk 32G --ssh-key ~/.ssh/id_ed25519.pub
"$OSMATES" vm start dev --wait agent                     # or a spec file: vm start <spec.json>
"$OSMATES" vm info dev                                   # host name, system and addresses, from the agent
"$OSMATES" vm list
"$OSMATES" vm screenshot <machine> --output screen.png
"$OSMATES" vm type <machine> "hello\n"
"$OSMATES" vm key <machine> ctrl+c
"$OSMATES" vm click <machine> 250 150 --button right
"$OSMATES" vm scroll <machine> 250 150 --dy 3
"$OSMATES" vm exec dev -- uname -a                       # through the guest agent, as root
"$OSMATES" vm exec dev --user "$USER" -- sh -c 'echo $HOME'
"$OSMATES" vm copy notes.txt dev:/tmp/                   # and back: vm copy dev:/tmp/notes.txt .
"$OSMATES" snapshot create dev --name clean --memory   # the machine keeps running
"$OSMATES" snapshot list dev
"$OSMATES" snapshot revert dev clean
"$OSMATES" vm stop dev
"$OSMATES" vm delete dev
echo "$PASSWORD" | "$OSMATES" vm create mac --image macos --password-stdin   # installs the newest macOS
"$OSMATES" vm start mac
echo "$PASSWORD" | "$OSMATES" vm create win --image windows --iso Win11_Arm64.iso --password-stdin
"$OSMATES" vm start win
```

`vm create --image macos` downloads Apple's newest restore image for this Mac, or installs the one `--ipsw` names,
and its first boot creates your account and logs in ([ADR-0017](docs/adr/0017-macos-machines.md)). Install
`OSMates Agent.pkg` from `/Volumes/My Shared Files` in the guest once to use `vm exec` and `vm copy` there
([ADR-0019](docs/adr/0019-macos-guest-agent.md)).

`vm create --image windows` installs Windows 11 Pro from the ISO image of Windows 11 for Arm that you download from
Microsoft, with a local account of your name and that password, in about 20 minutes
([ADR-0024](docs/adr/0024-windows-machines.md)). Its first start logs the account in. The machine has Secure Boot,
a TPM 2.0, a NAT network ([ADR-0026](docs/adr/0026-hypervisor-network.md)) and a power button, which `vm stop`
presses ([ADR-0027](docs/adr/0027-power-button.md)). Setup installs the guest agent as a service, which answers over
a USB serial port and runs commands as LocalSystem ([ADR-0028](docs/adr/0028-windows-guest-agent.md)): `vm exec win
-- cmd.exe /c ver`, `vm copy notes.txt win:C:\Users\Public\`. Its snapshots hold the disk, not the memory
([ADR-0029](docs/adr/0029-hypervisor-snapshots.md)). Its display is a virtio GPU at 1920x1200, with the display
driver of virtio-win, which the app carries ([ADR-0030](docs/adr/0030-virtio-gpu.md)).

`vm create` makes a Linux machine from a vendor cloud image (Debian 13, Ubuntu 26.04 or Fedora 44), configured by
cloud-init: an account named after you, with sudo and the SSH keys you pass. The first machine from an image
downloads it. Machines live in `~/Library/Application Support/OSMates/Machines`, and images in
`~/Library/Caches/OSMates/Images`. The guest agent, which `vm exec` and `vm copy` use, needs no network or SSH
key: it answers the host over vsock ([ADR-0016](docs/adr/0016-guest-agent.md)), or a serial port in Windows.
`vm start --wait agent` returns
once it answers, with the guest's addresses, and `vm info` shows them later.

Agents use the same operations over MCP. Register `osmates mcp` with the agent:

```sh
claude mcp add osmates -- "$OSMATES" mcp       # Claude Code
codex mcp add osmates -- "$OSMATES" mcp        # Codex
gemini mcp add -s user osmates "$OSMATES" mcp  # Gemini CLI
```

The tools are `vm_list`, `vm_create`, `vm_start`, `vm_stop`, `vm_exec`, `vm_read_file`, `vm_write_file`,
`vm_snapshot`, `vm_snapshots`, `vm_revert`, `screen_capture` and `input_actions`.

A spec is a `VirtualMachineSpec` in JSON; `display` (`{"width": 1024, "height": 768}`) gives the machine a screen,
a keyboard and a pointer. Coordinates are guest pixels from the top-left corner, as in screenshots.

## Layout

| Path | Contents |
|---|---|
| `OSMates/` | the app |
| `OSMatesWorker/` | the worker app; one instance runs one VM |
| `OSMatesDaemon/` | `osmatesd`, the per-user LaunchAgent |
| `OSMatesCLI/` | `osmates`, the command-line tool |
| `Packages/OSMatesKit/` | shared modules (domain, use cases, adapters) and their tests |
| `osmates-agent/` | the guest agent, in Rust |
| `ThirdParty/` | files from other projects that the app carries, with their licenses |
| `Configs/` | build settings shared by every target |
| `scripts/` | building the test guest and the guest agent |
| `docs/` | roadmap, architecture, decisions, spike reports |
| `.github/workflows/` | CI: lint, unit tests and an unsigned build |

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md).

## License

OSMates is released under the [MIT License](LICENSE).
