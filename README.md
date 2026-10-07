# OSMates

A native macOS app that runs macOS, Linux and Windows virtual machines on Apple silicon and lets AI agents
operate them over MCP. OSMates uses public Apple APIs only.

Status: early development. See [`docs/architecture.md`](docs/architecture.md) for how the code is
organised and [`docs/adr`](docs/adr) for the decisions behind it.

## Requirements

- macOS 27 on an Apple silicon Mac
- Xcode 27.1 or later (Swift 6.4); nothing else needs installing

Signing uses the development team in `Configs/Shared.xcconfig`.

## Building and testing

```sh
make build          # builds and signs .build/xcode/Build/Products/Debug/OSMates.app
make test           # unit tests of the shared modules
make integration    # end-to-end tests with real VMs (builds the app and the Linux test guest first)
make format         # formats the Swift sources with swift-format
make lint           # checks formatting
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
"$OSMATES" vm start dev                                  # or a spec file: vm start <spec.json>
"$OSMATES" vm list
"$OSMATES" vm screenshot <machine> --output screen.png
"$OSMATES" vm type <machine> "hello\n"
"$OSMATES" vm key <machine> ctrl+c
"$OSMATES" vm click <machine> 250 150 --button right
"$OSMATES" vm scroll <machine> 250 150 --dy 3
"$OSMATES" snapshot create dev --name clean --memory   # the machine keeps running
"$OSMATES" snapshot list dev
"$OSMATES" snapshot revert dev clean
"$OSMATES" vm stop dev
"$OSMATES" vm delete dev
```

`vm create` makes a Linux machine from a vendor cloud image (Debian 13, Ubuntu 26.04 or Fedora 44), configured by
cloud-init: an account named after you, with sudo and the SSH keys you pass. The first machine from an image
downloads it. Machines live in `~/Library/Application Support/OSMates/Machines`, and images in
`~/Library/Caches/OSMates/Images`. A machine writes `OSMATES-READY` and its address to its `serial.log` when it has
booted.

Agents use the same operations over MCP. Register `osmates mcp` with the agent:

```sh
claude mcp add osmates -- "$OSMATES" mcp       # Claude Code
codex mcp add osmates -- "$OSMATES" mcp        # Codex
gemini mcp add -s user osmates "$OSMATES" mcp  # Gemini CLI
```

The tools are `vm_list`, `vm_create`, `vm_start`, `vm_stop`, `vm_snapshot`, `vm_snapshots`, `vm_revert`,
`screen_capture` and `input_actions`.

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
| `Configs/` | build settings shared by every target |
| `scripts/` | test-guest tooling |
| `docs/` | architecture, decisions, spike reports |
| `.github/workflows/` | CI: lint, unit tests and an unsigned build |

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md).

## License

OSMates is released under the [MIT License](LICENSE).
