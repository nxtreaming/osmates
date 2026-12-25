<img src=".github/images/icon.png" width="96" height="96" alt="OSMates icon">

# OSMates

Run Windows 11, Linux and macOS virtual machines on your Mac. Use them in a window, from Terminal, or through your AI
agent.

```sh
brew install --cask osmates
```

Or [download the disk image](https://osmates.com/download). You need a Mac with Apple silicon and macOS 26.4 or
later. [Some features](https://osmates.com/docs/requirements) need macOS 27.

[Website](https://osmates.com) | [Docs](https://osmates.com/docs) | [Why OSMates](https://osmates.com/docs/why-osmates) | [Releases](https://github.com/osmates/osmates/releases) | [Ask a question](https://github.com/osmates/osmates/discussions/categories/q-a)

<picture><source media="(prefers-color-scheme: dark)" srcset=".github/images/desktop-dark.webp"><img src=".github/images/desktop-light.webp" alt="A Mac desktop with three OSMates windows: Windows 11 in front, Debian and macOS behind it."></picture>

## What you can do

<table>
<tr>
<td width="50%" valign="top">
<picture><source media="(prefers-color-scheme: dark)" srcset=".github/images/apps-dark.webp"><img src=".github/images/apps-light.webp" alt="Windows Notepad and Calculator, each in a Mac window, beside the Mac's Calculator."></picture>
<p><b>Use Windows apps like Mac apps.</b> Each gets its own window and Dock icon. <a href="https://osmates.com/docs/apps-only">Apps Only</a></p>
</td>
<td width="50%" valign="top">
<picture><source media="(prefers-color-scheme: dark)" srcset=".github/images/agent-dark.webp"><img src=".github/images/agent-light.webp" alt="OSMates asks whether Claude Code may use a Windows 11 machine, and for how long."></picture>
<p><b>Give an agent a machine.</b> It asks you first, and its tools never run programs on your Mac. <a href="https://osmates.com/docs/agents">Connect an agent</a></p>
</td>
</tr>
<tr>
<td width="50%" valign="top">
<img src=".github/images/game.webp" alt="A red van drives toward a small town in the Truck Town demo.">
<p><b>Play Windows games.</b> Direct3D 12 and older, and Vulkan, draw on your Mac's GPU. <a href="https://osmates.com/games">See one run</a></p>
</td>
<td width="50%" valign="top">
<picture><source media="(prefers-color-scheme: dark)" srcset=".github/images/linux-dark.webp"><img src=".github/images/linux-light.webp" alt="A Debian desktop in an OSMates window."></picture>
<p><b>Start a Linux desktop or server.</b> OSMates downloads the image and checks its signature. <a href="https://osmates.com/linux">Linux on your Mac</a></p>
</td>
</tr>
</table>

You also get [snapshots](https://osmates.com/docs/snapshots), [shared folders](https://osmates.com/docs/files),
[network rules](https://osmates.com/docs/egress), [CI runners](https://osmates.com/docs/ci-runners), and
[SDKs for Python and TypeScript](https://osmates.com/docs/sdk).

OSMates is in beta. Read [what isn't there yet](https://osmates.com/docs/not-yet) and the
[known issues](https://osmates.com/docs/known-issues) first. Windows needs your own license.

## Quick start

Open OSMates once. In Settings > Command Line, turn on **osmates in Terminal** and **Add ~/.local/bin to the PATH**,
then open a new Terminal window.

```sh
osmates vm create dev --image debian-13
osmates vm start dev --wait agent
osmates vm exec dev -- uname -a
```

Connect Claude Code, or [another agent](https://osmates.com/docs/agents):

```sh
osmates mcp install claude-code
```

## How it works

- **Windows and FreeBSD** run on OSMates' own engine, written in Swift on Apple's Hypervisor framework.
- **macOS and Linux** run on Apple's Virtualization framework. Linux can use OSMates' engine too.
- **Each machine is its own process.** If one crashes, the rest carry on.
- **Windows 3D** goes through OSMates' forks of [DXMT](https://github.com/osmates/dxmt) and
  [Mesa](https://github.com/osmates/mesa) to Metal, in a sandboxed process.

Read the [architecture](docs/architecture.md) and the [threat model](docs/threat-model.md).

Coding agents write most of the code and docs here. The maintainer decides what gets built and how it should behave.
You can check the work in the [decision records](docs/adr/README.md), the [tests](docs/development/testing.md) and the
[guest tests](docs/development/guest-tests.md).

## Free and Pro

Free is for any use, work included, and needs no account. It runs every system.
[Pro and Team](https://osmates.com/docs/editions) add features such as credentials that never enter the
machine, and [moving a machine between your Macs](https://osmates.com/docs/roaming).

This repository holds all of it except `Packages/OSMatesEdition/Pro`, the private package that signs in to an account.
A build from source has no account. It runs everything until OSMates 1.0, then runs as Free.

## Build from source

You need an Apple silicon Mac with macOS 27, Xcode 27.1 or later, [rustup](https://rustup.rs), Homebrew, and an Apple
Account in Xcode.
The first build also makes libtpms and the 3D renderers, which takes a while and up to 30 GB of free disk.

```sh
git clone https://github.com/osmates/osmates.git
cd osmates
brew install autoconf automake libtool meson ninja cmake pkgconf python@3.14 llvm spirv-llvm-translator spirv-tools bison
xcodebuild -downloadComponent MetalToolchain
```

Tell the build to sign with your team, as [Signing](docs/development/setup.md#signing) shows. Then build and open it:

```sh
make build
open .build/xcode/Build/Products/Debug/OSMates.app
```

Your build runs machines on both engines. It can't pass your Mac's USB devices to one, since that entitlement needs the
OSMates team's profile.
[Building](docs/development/building.md) lists the make targets, and the [development docs](docs/development/index.md)
cover testing and releases.

## Contribute

Report a bug or ask for a feature in [issues](https://github.com/osmates/osmates/issues/new/choose).
Read [Contributing](CONTRIBUTING.md) before you open a pull request, and sign off each commit with `git commit -s`.
Report a vulnerability privately, as [SECURITY.md](SECURITY.md) explains.

## Star history

<a href="https://star-history.com/#osmates/osmates&amp;Date"><picture><source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=osmates/osmates&amp;type=Date&amp;theme=dark"><img src="https://api.star-history.com/svg?repos=osmates/osmates&amp;type=Date" width="600" alt="Line chart of this repository's GitHub stars over time."></picture></a>

## License

The code is under the [MIT License](LICENSE). TablePro, the copyright holder, is the name OSMates' maker publishes apps
under. The official app adds the private package under the
[OSMates License Agreement](docs/legal/eula.md).
The name and icon aren't covered: a build you share needs [its own](TRADEMARKS.md).
OSMates also includes [third-party components](ThirdParty/README.md#licenses-and-notices).

The pictures of Windows are used with permission from Microsoft. Microsoft and Windows are trademarks of the Microsoft
group of companies. Mac and macOS are trademarks of Apple Inc., registered in the U.S. and other countries and regions.
Linux® is the registered trademark of Linus Torvalds in the U.S. and other countries.
