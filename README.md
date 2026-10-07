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
"$APP/Contents/Helpers/osmates" status
"$APP/Contents/Helpers/osmates" vm start <spec.json>
```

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
