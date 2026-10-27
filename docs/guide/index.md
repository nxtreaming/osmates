# OSMates docs

OSMates runs Windows on its own engine on Apple's Hypervisor.framework, and Linux and macOS on Apple's Virtualization.framework; it doesn't run or include QEMU. The engine is written in Swift.

You make and run machines in the app, or script them with the `osmates` command. Your AI agent gets the same machines over MCP.

## Get started

- [Requirements](requirements.md): the Mac you need, and what each machine gets.
- [Install OSMates](install.md): download it, register its service, update it or remove it.
- [License](license.md): who pays, and the license file on a company's Macs.
- [What isn't there yet](not-yet.md), and the limits Apple sets.
- [Known issues](known-issues.md), each with what to do about it.
- [FAQ](faq.md)

## Use it

- [The app](app.md): the library, a machine's window and their settings.
- [Windows](windows.md), [Linux](linux.md) and [macOS](macos.md) machines.
- [Snapshots, clones and suspend](snapshots.md)
- [Files, the clipboard and shared folders](files.md)
- [Network, forwarded ports and SSH](network.md)
- [AI agents](agents.md)
- [The command line](cli.md)
- [The Windows guest agent](windows-guest-agent.md): what Windows does with it, and how to allow it.

## Look something up

- [Commands](https://osmates.com/docs/cli): every `osmates` command and option.
- [MCP tools](https://osmates.com/docs/mcp): every tool, its parameters and the profiles that list it.
- [Changelog](https://osmates.com/changelog): what each release changed.

## See how it fits together

Each machine runs in a process of its own, under `osmatesd`, a background service for your user. Quit the app and your machines keep running. If the service restarts, they're still there.

Inside each guest, OSMates' guest agent runs programs and copies files. It needs no network or SSH key in the guest. When a machine starts with a guest agent from another build, OSMates replaces it with the app's own.
