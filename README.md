<img src=".github/images/icon.png" width="96" height="96" alt="OSMates icon">

# OSMates

Run Windows, Linux and macOS virtual machines on your Mac. Let an AI agent drive them.

OSMates is open source under the [MIT License](LICENSE).
[Why OSMates](https://osmates.com/docs/why-osmates) lists what it's built on and what's free, with a link to check each
fact.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/showcase-dark.png">
  <img src=".github/images/showcase-light.png" alt="OSMates library with a macOS preview beside Ubuntu and Windows machine windows.">
</picture>

Used with permission from Microsoft. Microsoft and Windows are trademarks of the Microsoft group of companies.<br>
Mac and macOS are trademarks of Apple Inc., registered in the U.S. and other countries and regions.<br>
Linux® is the registered trademark of Linus Torvalds in the U.S. and other countries.<br>
Ubuntu is a registered trademark of Canonical Ltd.

## Run your machines

Create a machine in the app or from Terminal.
Quit the app and your machines keep running.

- Install Windows 11 from Microsoft's Arm64 ISO, with setup and sign-in done for you.
- Pick a Linux image and let OSMates download it and check its signature.
- Install macOS from Apple's restore image.
- Take a snapshot before a change. Revert if it breaks the machine.
- Run programs and copy files through the guest agent.
- Give your AI agent a desktop to work in over MCP.

Windows runs on the OSMates engine, written in Swift on Apple's Hypervisor framework.
macOS and, by default, Linux run on Apple Virtualization.
A Linux server can run on the OSMates engine instead.

## Requirements

You need macOS 26.4 or later on a Mac with Apple silicon.
USB devices in machines, 3D acceleration and Secure Boot for Linux on Apple Virtualization, and unattended setup of
macOS machines need macOS 27.
See [system requirements](https://osmates.com/docs/requirements) for memory and disk space.
Windows needs your own license.

## Get OSMates

OSMates is in beta. It's early. Expect bugs.

Download the official app from the [latest release](https://github.com/osmates/osmates/releases). It needs macOS 26.4 or
later on Apple silicon. It runs Free, and Pro once you sign in with [Pro early access](https://osmates.com/pricing).
Follow the [installation guide](https://osmates.com/docs/install).
Read [what isn't there yet](https://osmates.com/docs/not-yet) and the [known issues](https://osmates.com/docs/known-issues) before you start.

You can also [build OSMates from source](#build-from-source).

## Quick start

Open OSMates once to register its background service.
In Settings > Command Line, turn on **osmates in Terminal** and **Add ~/.local/bin to the PATH**.
Then open a new Terminal window.

Try a command in a Debian machine:

```sh
osmates vm create dev --image debian-13
osmates vm start dev --wait agent
osmates vm exec dev -- uname -a
osmates vm stop dev
```

To use the app instead, choose Create Debian Machine in the welcome window.
[Connect an AI agent](https://osmates.com/docs/agents) when you're ready to give it work.

## Free, Pro and Team

OSMates Free is for any use, work included, and needs no account.
This repository holds all of OSMates, Pro's features included, except one private package, `Packages/OSMatesEdition/Pro`, which signs in to the account that sets each Mac's edition.
The official app from osmates.com adds it.
[Choose an edition](https://osmates.com/docs/editions) says what Pro and Team add.

A build from source has no account and sends nothing.
Before OSMates 1.0, it runs everything. From 1.0, it runs as Free.
Free runs every system, with snapshots, clones, shared folders, networks, remote connections, and agents over the
command line and MCP.

## Build from source

You need an Apple silicon Mac with macOS 27, Xcode 27.1 or later, [rustup](https://rustup.rs) and Homebrew.
The first build also makes libtpms and the renderer for accelerated Linux guests, which takes a while and up to 30 GB of
free disk.

```sh
git clone https://github.com/osmates/osmates.git
cd osmates
brew install autoconf automake libtool meson ninja cmake pkgconf python@3.14 llvm spirv-llvm-translator spirv-tools
xcodebuild -downloadComponent MetalToolchain
make check
make build XCODEBUILD_FLAGS=CODE_SIGNING_ALLOWED=NO
```

`make check` runs lint and the unit tests. The unsigned build compiles every program, as CI does, but can't run
machines. A build that runs machines is signed by the OSMates team for now:
[Setup](docs/development/setup.md#signing) explains what a build outside that team can do.
[Building](docs/development/building.md) lists the make targets, and the [development docs](docs/development/index.md)
cover testing and releases.

## Read the docs

Read the [user guide at osmates.com/docs](https://osmates.com/docs).
Its source is [osmates/docs](https://github.com/osmates/docs).
The [command-line guide](https://osmates.com/docs/cli) covers scripting.
The [architecture overview](docs/architecture.md) explains how the parts fit together.
See the [threat model](docs/threat-model.md) for trust boundaries and limits.

## Ask a question or report a problem

Ask how to do something in [Q&A on GitHub Discussions](https://github.com/osmates/osmates/discussions/categories/q-a).
Search it first, since someone may have asked already.
Report a bug or request a feature in [GitHub issues](https://github.com/osmates/osmates/issues/new/choose).
Beta testers can also [post in the feedback forum](https://osmates.com/docs/report-a-problem).

Report a vulnerability privately, as [SECURITY.md](SECURITY.md) explains. Never in a public issue or discussion.

## Contribute

Read [Contributing](CONTRIBUTING.md) before you open a pull request.
Every commit needs a sign-off under the Developer Certificate of Origin: `git commit -s` adds it.
Follow the [Code of Conduct](CODE_OF_CONDUCT.md) in issues and reviews.

## License

The code is under the [MIT License](LICENSE). A build you make from it is yours under that license.
The official app from osmates.com adds a private package under the [OSMates License Agreement](docs/legal/eula.md).
The MIT License doesn't cover the OSMates name and icon. [TRADEMARKS.md](TRADEMARKS.md) says how you may use them, and
that a build you share needs a name and icon of its own.
See [third-party licenses and notices](ThirdParty/README.md#licenses-and-notices) for the components OSMates includes
and downloads.
