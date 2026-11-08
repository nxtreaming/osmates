# Get started with OSMates

Run Windows, Linux and macOS virtual machines on your Mac. Start here to create a machine, use it and keep your work.

## Set up your first machine

1. [Check the requirements](requirements.md) for your Mac and the system you want to run.
2. [Install OSMates](install.md) and connect your private beta account for updates.
3. [Create a machine](app.md#create-a-machine). Follow the steps for [Windows](windows.md), [Linux](linux.md) or [macOS](macos.md).
4. [Use the app](app.md) to open the machine, change its settings and shut it down.

## Work with your machine

- [Copy files and share folders](files.md), or use the Windows clipboard.
- [Take snapshots](snapshots.md) before a change, make a clone or suspend your work.
- [Connect to your machine](network.md) with SSH, forward a port or limit network access.
- [Connect an AI agent](agents.md) and choose what it may do.
- [Connect clients and other Macs](remote.md) to connect over HTTP or pair another Mac.
- [Use the command line](cli.md) to run tasks from Terminal.
- [Write scripts for OSMates](api.md) using the behavior OSMates keeps between releases.

A guest is the system running inside a machine. Its guest agent runs commands and copies files for OSMates. It needs no network connection or SSH key. When a machine starts with a guest agent from another build, OSMates replaces it with the app's copy.

## Find help

- [Known issues](known-issues.md) lists problems and what to do about them.
- [What isn't there yet](not-yet.md) covers missing features and limits set by Apple.
- [Report a problem](diagnostics.md) explains diagnostics, crash reports and usage statistics.
- [Allow the Windows guest agent](windows-guest-agent.md) explains how to let it run when Windows blocks it.
- [FAQ](faq.md) answers common questions.

## Look something up

- [Commands](https://osmates.com/docs/cli): every `osmates` command and option.
- [MCP tools](https://osmates.com/docs/mcp): each tool, its parameters and profiles.
- [Changelog](https://osmates.com/changelog): what changed in each release.
