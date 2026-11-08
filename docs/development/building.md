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
| `make virgl` | Build the [renderer of accelerated Linux guests](#renderer-for-accelerated-linux-guests). |
| `make format` | Format Swift with `swift-format` and Rust with `cargo fmt` and `rustfmt` for fuzz targets. |
| `make lint` | Check shell syntax, ADR indexing, formatting, interface rules, catalog keys and the agent with clippy. |
| `make docs-reference` | Generate `docs/reference`, including CLI and MCP reference, `api.json` and schemas. |
| `make api-baseline` | Fetch the last release's API reference into `.build/api-baseline`. |
| `make cask-check` | Run Homebrew style, audit and livecheck on the cask. Requires Homebrew. |
| `make release VERSION=0.2.0 CHANNEL=beta` | Create a signed, notarized beta and appcast in `.build/release/0.2.0`. |
| `make sbom DMG=<image>` | Write the disk image's SPDX document and WinFsp source beside it. |
| `make publish VERSION=0.2.0` | Upload the prepared release to the bucket behind `OSMATES_DOWNLOADS`. |
| `make announce VERSION=0.2.0` | Post its notes to `#osmates-releases` on Discord. |
| `make clean` | Remove `.build`, the package build folder, libtpms, the renderer and the agent's `target` folder. |

## Renderer for accelerated Linux guests

`make virgl` runs `scripts/build/build-virgl.sh`, which builds three xcframeworks in `Packages/OSMatesKit/Frameworks`:
`CVirgl.xcframework`, virglrenderer and libepoxy as one static library with a module map, and `libEGL.xcframework` and
`libGLESv2.xcframework`, ANGLE's libraries on Metal, dynamic and signed ad hoc. A bundle that links them embeds
`libEGL.dylib` and `libGLESv2.dylib` in one folder on its rpath, such as `Contents/Frameworks`, where libepoxy finds
them by name. The revisions, checksums and patches are in `ThirdParty/angle`, `ThirdParty/libepoxy` and
`ThirdParty/virglrenderer`. The script needs:

- Meson, Ninja and pkg-config: `brew install meson ninja pkgconf`.
- PyYAML for the `python3` on the `PATH`: `python3 -m pip install --user pyyaml`, or `brew install pyyaml` for
  Homebrew's.
- Xcode's Metal Toolchain: `xcodebuild -downloadComponent MetalToolchain`.
- Up to 30 GB of free disk. The script fetches depot_tools, then ANGLE and its dependencies with gclient, into
  `.build/virgl` and keeps them for the next build, with the caches and state of depot_tools' tools;
  `rm -rf .build/virgl` frees the space.

It stops at the first missing tool with the command that installs it, keeps each step's output in `.build/virgl/logs`,
and replaces the xcframeworks only once all three are built.

See [Releasing](releasing.md) for credentials and publishing, [Guest agent development](guest-agent.md) for its builds,
and [Writing docs](docs.md) for generated reference updates.

## Tests in Xcode

Follow [Unit tests](testing.md#unit-tests) for the Xcode scheme and its build prerequisites.

See also: [Development docs](index.md), [Code conventions](conventions.md).
