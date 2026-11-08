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
| `make agent` | Build the guest agents into `.build/agent`. |
| `make agent-variant` | Build agents with another protocol for integration tests. |
| `make update-variant` | Build the next app variant in `.build/xcode-update-variant` for update tests. |
| `make libtpms` | Build libtpms and OpenSSL's libcrypto for the TPM. Swift build targets make it first. |
| `make format` | Format Swift with `swift-format` and Rust with `cargo fmt` and `rustfmt` for fuzz targets. |
| `make lint` | Check shell syntax, ADR indexing, formatting, interface rules, catalog keys and the agent with clippy. |
| `make docs-reference` | Generate `docs/reference`, including CLI and MCP reference, `api.json` and schemas. |
| `make api-baseline` | Fetch the last release's API reference into `.build/api-baseline`. |
| `make cask-check` | Run Homebrew style, audit and livecheck on the cask. Requires Homebrew. |
| `make release VERSION=0.2.0 CHANNEL=beta` | Create a signed, notarized beta and appcast in `.build/release/0.2.0`. |
| `make sbom DMG=<image>` | Write the disk image's SPDX document and WinFsp source beside it. |
| `make publish VERSION=0.2.0` | Upload the prepared release to the bucket behind `OSMATES_DOWNLOADS`. |
| `make announce VERSION=0.2.0` | Post its notes to `#osmates-releases` on Discord. |
| `make clean` | Remove `.build`, the package build folder, libtpms and the agent's `target` folder. |

See [Releasing](releasing.md) for credentials and publishing, [Guest agent development](guest-agent.md) for its builds,
and [Writing docs](docs.md) for generated reference updates.

## Tests in Xcode

Follow [Unit tests](testing.md#unit-tests) for the Xcode scheme and its build prerequisites.

See also: [Development docs](index.md), [Code conventions](conventions.md).
