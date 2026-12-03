# Contributing to OSMates

Use this guide to report a bug, propose a change and prepare a pull request.
The [development docs](docs/development/index.md) cover building, testing and code conventions.

## Report a bug

Search existing issues first, then open a bug report with steps to reproduce it.
Include your macOS and OSMates versions, Mac model, guest system, expected result and actual result.
Add relevant logs or screenshots, with personal information removed.

Report security vulnerabilities through [SECURITY.md](SECURITY.md), not in a public issue.
Follow the [Code of Conduct](CODE_OF_CONDUCT.md) in issues and reviews.

## Propose a change

Open an issue before starting a feature or a substantial change.
Explain the problem, who it affects and the result you want.
Link the issue in your pull request so reviewers can follow the context.

Read [Architecture](docs/architecture.md) and the relevant [ADRs](docs/adr/README.md).
Use [Code conventions](docs/development/conventions.md) when editing the code.
See [Architecture decisions](docs/development/docs.md#architecture-decisions) for changes that need an ADR.

## Build

Use an Apple silicon Mac with macOS 27 and Xcode 27.1 or later. OSMates runs on macOS 26.4 and later
([ADR-0221](docs/adr/0221-current-and-previous-macos.md)), and every suite runs on 27.
Install [rustup](https://rustup.rs), then run these commands from the repository root:

```sh
brew install autoconf automake libtool meson ninja cmake pkgconf python@3.14 llvm spirv-llvm-translator spirv-tools
xcodebuild -downloadComponent MetalToolchain
make build
open .build/xcode/Build/Products/Debug/OSMates.app
```

[Setup](docs/development/setup.md) covers toolchains and signing.
[Building](docs/development/building.md) lists targets and how to run the build's background service.

## Check your change

Before a push or pull request, run:

```sh
make check
```

This runs lint and unit tests. [Testing](docs/development/testing.md) explains the other checks.
For workers, networking or the daemon, run the relevant [guest tests](docs/development/guest-tests.md).
A behavior change also needs the [user guide](https://github.com/osmates/docs) updated: open a draft pull request in
osmates/docs that names this one, such as `osmates/osmates#123`.
Regenerate the [reference](docs/development/docs.md#generated-reference) when commands or tools change.

## Commits and pull requests

Keep each commit to one logical change and make sure it builds.
Use a conventional commit subject in the imperative, such as `fix: restore a stopped machine` or
`docs: explain guest setup`.

A pull request explains what changed, why it changed and how it was tested.
Name the integration tests you ran for changes to workers, networking or the daemon.
For visible changes, include before and after screenshots in light and dark and note anything the
[screenshot harness](docs/development/testing.md#screenshots) cannot draw.
The [CI checks](docs/development/testing.md#ci-checks) also verify generated docs and schemas.

## Developer Certificate of Origin

Every commit needs a `Signed-off-by:` line with your name and email.
`git commit -s` adds it. This certifies the [Developer Certificate of Origin 1.1](https://developercertificate.org).
A pull request with an unsigned-off commit is not merged.
`git rebase --signoff origin/main` adds the line to every commit of a branch.

## License

By contributing, you agree that your contributions are licensed under the project's [MIT License](LICENSE).
