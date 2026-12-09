# Build and test the guest agent

Build the Rust agents and run the tests that need a guest desktop or system account.

## Build

The agent lives in `osmates-agent/`. [Setup](setup.md) covers rustup, the pinned toolchain and llvm-mingw.
Run `make agent` from the repository root to build the agents into `.build/agent` for
`aarch64-unknown-linux-musl`, `aarch64-pc-windows-gnullvm` and `aarch64-apple-darwin`.
`make agent-variant` builds a different protocol for the app's replacement tests
([ADR-0040](../adr/0040-guest-agent-updates-itself.md)).

Run the Cargo commands below from `osmates-agent/`. `make test-agent`, which `make test` and `make check` run, runs
`cargo test --locked` on the Mac. CI also runs it on arm64 Linux, where the tests of the Linux-only code, such as the
clipboard's and Hyprland's, run too.

`osmates-agent/macos/capture` is the Swift package of `osmates-capture`, the program a view of a macOS machine runs
in the guest ([ADR-0174](../adr/0174-remote-view-and-control.md)). `make agent` builds it into OSMates Agent.app, and
`make test-agent` runs its tests.

`osmates-agent/linux/pipewire` holds `osmates-agent-pipewire`, the C program that reads a Wayland desktop's
ScreenCast stream for a view through libpipewire
([ADR-0246](../adr/0246-wayland-screens-through-the-screencast-portal.md)).
`scripts/build/build-pipewire-helper.sh .build/pipewire-helper` builds it against Debian's packages, which
`make agent`, `make agent-variant` and `make lint` do first, and the Linux agent carries it: a musl build fails without
it, and a test build on Linux carries none. Its protocol with `session screencast` is tested from the Rust side
(`capture::screencast`); the helper itself runs only in a guest.

## Windows tests

The agent's Windows tests need a Windows guest with a user signed in, and LocalSystem outside the agent's job: a
process in that job cannot start one in the user's session. Build them with
`cargo test --no-run --target aarch64-pc-windows-gnullvm`, copy the executable's test executable, the one it names for
`src/main.rs`, into one folder of the guest beside the agent's `osmates-agent.exe`, which the tests start as the
session helper, and start it with
`Invoke-CimMethod -ClassName Win32_Process -MethodName Create` from `vm exec`, its output redirected to a file. The
tests marked `#[ignore]` need the user's desktop, where Windows delivers a drop and a drag and
`display::windows::set_mode_reads_back_the_source_mode` changes the display mode: run them with `--ignored` from
`vm exec --desktop`. The accessibility tests among them open windows of their own, and two hang PowerShell forms for
10 and 20 seconds, then end them ([ADR-0058](../adr/0058-windows-accessibility-tree.md)).
`logon::tests::reads_the_password_box_as_localsystem` is the exception: run it with nobody signed in, once a key has
shown the login screen's password box, through `Invoke-CimMethod` as above, not `vm exec --desktop`
([ADR-0145](../adr/0145-windows-login-waits-for-password-focus.md)). The
library's tests, for `src/lib.rs`, read the fuzz corpus from the checkout and run on the Mac.

## macOS share tests

The macOS integration suite runs `a_replay_reaches_a_kqueue_watch` in its guest when
`OSMATES_AGENT_TESTS_MACOS` names the agent's test executable. Build it with:

```sh
cargo test --no-run --release --target aarch64-apple-darwin
```

See [Guest tests](guest-tests.md#shares-and-discs) for the integration setup.

## Fuzz targets

Follow [Guest agent targets](testing.md#guest-agent-targets) to run cargo-fuzz, replay findings and regenerate
seeds. The [threat model](../threat-model.md#inside-the-guest) describes the inputs those targets cover.

See also: [Development docs](index.md), [Fuzz testing](testing.md#fuzz-testing), [Code placement](conventions.md#where-code-goes).
