# OSMates docs

OSMates runs Windows on its own engine on Apple's Hypervisor.framework, and Linux and macOS on Apple's Virtualization.framework; it doesn't run or include QEMU. The engine is written in Swift.

You make and run machines in the app, or script them with the `osmates` command. Your AI agent gets the same machines over MCP or with `osmates agent`.

## Get started

- [Requirements](requirements.md): the Mac you need, and what each machine gets.
- [Install OSMates](install.md): download it, open it, update it or remove it.
- [What isn't there yet](not-yet.md): what's missing, what's planned and the limits Apple sets.
- [Known issues](known-issues.md), each with what to do about it.
- [Report a problem](diagnostics.md): the diagnostics archive, and the crash reports and usage statistics you can turn on.
- [FAQ](faq.md)

## Use it

- [The app](app.md): the library, a machine's window and their settings.
- [Windows](windows.md), [Linux](linux.md) and [macOS](macos.md) machines.
- [Snapshots, clones and suspend](snapshots.md)
- [Files, the clipboard and shared folders](files.md)
- [Network, forwarded ports and SSH](network.md)
- [AI agents](agents.md)
- [Remote](remote.md): MCP over HTTP on this Mac, with a token you make.
- [The command line](cli.md)
- [Scripts and agents](api.md): what a script or an agent can rely on from one release to the next.
- [The Windows guest agent](windows-guest-agent.md): what Windows does with it, and how to allow it.

## Look something up

- [Commands](https://osmates.com/docs/cli): every `osmates` command and option.
- [MCP tools](https://osmates.com/docs/mcp): every tool, its parameters and the profiles that list it.
- [Changelog](https://osmates.com/changelog): what each release changed.

## See how it fits together

Each machine runs in a process of its own, under `osmatesd`, a background service for your user. Quit the app and your machines keep running. If the service restarts, they're still there.

Inside each guest, OSMates' guest agent runs programs and copies files. It needs no network or SSH key in the guest. When a machine starts with a guest agent from another build, OSMates replaces it with the app's own.
