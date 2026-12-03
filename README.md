<img src=".github/images/icon.png" width="96" height="96" alt="OSMates icon">

# OSMates

Run Windows, Linux and macOS virtual machines on your Mac. Let an AI agent drive them.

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

## Install

OSMates is in private beta. [Request an invite at osmates.com](https://osmates.com).
It's early. Expect bugs.

With an invite, follow the [installation guide](https://osmates.com/docs/install).
Read [what isn't there yet](https://osmates.com/docs/not-yet) and the [known issues](https://osmates.com/docs/known-issues) before you start.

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

## Read the docs

Read the [user guide at osmates.com/docs](https://osmates.com/docs).
Its source is [osmates/docs](https://github.com/osmates/docs).
The [command-line guide](https://osmates.com/docs/cli) covers scripting.
The [architecture overview](docs/architecture.md) explains how the parts fit together.
See the [threat model](docs/threat-model.md) for trust boundaries and limits.

## Build from source

Follow [setup](docs/development/setup.md) and [building](docs/development/building.md).
Use the [development docs](docs/development/index.md) for testing and release instructions.

## Contribute

Start with [Contributing](CONTRIBUTING.md) to report a bug or propose a change.
Report security issues as described in [SECURITY.md](SECURITY.md).

## License

OSMates source uses the [MIT License](LICENSE). A build you make from it is yours under that license.
The official app from osmates.com adds a private part under the [OSMates License Agreement](docs/legal/eula.md).
The name and icon follow the [trademark policy](docs/legal/trademarks.md).
See [third-party licenses and notices](ThirdParty/README.md#licenses-and-notices) for the components it includes and downloads.
