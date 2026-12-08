# Contributing to OSMates

Use this guide to report a bug, propose a change and get a pull request merged.
The [development docs](docs/development/index.md) cover building, testing and code conventions in depth.

## Report a bug

Search [existing issues](https://github.com/osmates/osmates/issues) first, then open a bug report with steps to
reproduce it. Include your macOS and OSMates versions, whether it's the official app or a build from source, your Mac
model, the guest system, what you expected and what happened. Add logs or screenshots with personal information removed.

Report a security vulnerability as [SECURITY.md](SECURITY.md) says, never in a public issue.
Follow the [Code of Conduct](CODE_OF_CONDUCT.md) in issues and reviews.

## Propose a change

Open an issue before you start a feature or a substantial change.
Explain the problem, who it affects and the result you want, and link the issue from your pull request.

Read the [architecture](docs/architecture.md) and the [ADRs](docs/adr/README.md) that touch your change.
A change to a recorded decision needs an ADR of its own, as [Architecture decisions](docs/development/docs.md#architecture-decisions)
explains.

## Set up and build

You need an Apple silicon Mac with macOS 27, Xcode 27.1 or later, [rustup](https://rustup.rs) and Homebrew. OSMates
runs on macOS 26.4 and later ([ADR-0221](docs/adr/0221-current-and-previous-macos.md)), and every suite runs on 27.
From the repository root:

```sh
brew install autoconf automake libtool meson ninja cmake pkgconf python@3.14 llvm spirv-llvm-translator spirv-tools
xcodebuild -downloadComponent MetalToolchain
make check
```

The first `make check` builds libtpms and the renderer for accelerated Linux guests before the tests. The renderer
fetches and builds ANGLE, its longest step, and needs up to 30 GB of free disk. Both are kept for later runs.
[Setup](docs/development/setup.md) covers the toolchains, and [Building](docs/development/building.md) the make targets.

### Without the private package

`Packages/OSMatesEdition/Pro` is a submodule of a private repository that only official builds carry. Its entry in
`.gitmodules` sets `update = none`, so your clone leaves the folder empty, and everything here builds and tests without
it. A build without it runs everything before OSMates 1.0, and runs as Free from 1.0
([Editions](docs/development/building.md#editions)). Don't try to check it out.

### Signing

`make check` needs no signing, and `make build XCODEBUILD_FLAGS=CODE_SIGNING_ALLOWED=NO` builds every program, as CI
does. That build can't run machines: its programs lack the virtualization and hypervisor entitlements, and only the
OSMates team can sign the worker for now. [Signing](docs/development/setup.md#signing) says what's missing. A
maintainer runs the signed checks your change needs, such as the [guest tests](docs/development/guest-tests.md) for
workers, networking and the daemon.

## Code style and checks

- Swift follows `swift-format` with the repository's `.swift-format`, and Rust follows `cargo fmt` and clippy with
  warnings as errors. `make format` formats both.
- Put code where [Code conventions](docs/development/conventions.md) says, and follow its interface, API and error
  rules.
- A comment says why, not what the code already shows.
- Tests come with the change. [Testing](docs/development/testing.md) lists the suites and how to run one.

Run this before every push:

```sh
make check
```

It runs `make lint` (formatting, interface rules, String Catalog keys, schemas, local links and clippy) and every test
goal but the timing tests and the fuzz corpus: the unit tests, the repository checks, the guest agent's tests and the
script and SDK checks. `make test` runs all of them, and CI runs each in a job of its own
([Testing](docs/development/testing.md#ci-checks)). A change to a view also needs a check on the real running window, as
[Interface checks](docs/development/testing.md#interface-checks) describes. Regenerate the
[reference](docs/development/docs.md#generated-reference) with `make docs-reference` when a command or an MCP tool
changes; CI fails if it differs from what the build prints.

A change in behavior also needs the [user guide](https://github.com/osmates/docs) updated. Open a draft pull request in
osmates/docs that names yours, such as `osmates/osmates#123`.

## Commits and pull requests

- Keep each commit to one logical change that builds.
- Write a conventional commit subject in the imperative, such as `fix: restore a stopped machine` or
  `docs: explain guest setup`.
- Sign off every commit, as the next section explains.
- In the pull request, say what changed, why, and how you tested it. Name the guest tests you ran, if any.
- For a visible change, add before and after screenshots of the whole running window in light and dark appearance.
- For a new or redone screen, start from a specimen of 2 to 4 variants of system controls, as
  [How a screen is made](docs/development/conventions.md#how-a-screen-is-made) says. Add the variants and why one won,
  and a screenshot beside the closest screen of an Apple app on the same macOS.

## Developer Certificate of Origin

OSMates takes contributions under the [Developer Certificate of Origin 1.1](https://developercertificate.org), with no
contributor license agreement. By signing off a commit, you certify that you wrote it or otherwise have the right to
submit it under the project's license.

Every commit needs a `Signed-off-by:` line with the name and email of its author:

```text
Signed-off-by: Your Name <you@example.com>
```

`git commit -s` adds it. To add it to every commit of a branch, run `git rebase --signoff origin/main`, then push with
`--force-with-lease`. CI's Sign-off check fails a pull request with a commit that has no sign-off, or one that doesn't
match the commit's author. Sign-off starts with the repository's publication; commits before it don't have one.

## How pull requests are reviewed

- A maintainer reviews every pull request. The CI run of a first-time contributor waits for a maintainer to approve it.
- [CI](docs/development/testing.md#ci-checks) must pass: lint, unit tests and build, schemas, docs links and sign-off.
- The reviewer may ask for changes. Push new commits to the same branch, signed off, rather than opening a new pull
  request.
- A maintainer runs the signed and guest checks a change needs before merging it.
- Pull requests merge with a merge commit, so keep your commits readable.

## License

By contributing, you agree that your contributions are licensed under the project's [MIT License](LICENSE).
The OSMates name and icon aren't part of that license: see [TRADEMARKS.md](TRADEMARKS.md).
